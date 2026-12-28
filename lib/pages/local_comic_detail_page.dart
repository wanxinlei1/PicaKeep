import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:flutter/services.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:photo_view/photo_view.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/components/archive_password_dialog.dart';
import 'package:picakeep/components/info_value_action.dart';
import 'package:picakeep/components/scrollable.dart';
import 'package:picakeep/components/work_cover.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/archive/archive_memory_cache.dart';
import 'package:picakeep/foundation/archive/archive_password_store.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/download_export/download_export_page.dart';
import 'package:picakeep/foundation/download_export/download_export_preferences.dart';
import 'package:picakeep/foundation/download_export/download_export_sources.dart';
import 'package:picakeep/foundation/download_export/download_export_models.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/pixiv_detail_session.dart';
import 'package:picakeep/foundation/pixiv_local_detail.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorites_update.dart'
    show sanitizeFavoriteTags;
import 'package:picakeep/foundation/favorite_source_id.dart' as source_id_rules;
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/foundation/venera_match_source_key.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/source_open_candidates.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:picakeep/foundation/local_detail_recommendation.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:picakeep/foundation/trash.dart';
import 'package:picakeep/foundation/untranslated_tags/untranslated_tag_coordinator.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:picakeep/tools/read_history_helper.dart';
import 'package:picakeep/pages/online_comic/eh_content_warning.dart';
import 'package:picakeep/pages/online_comic/pixiv_author_link.dart';
import 'package:picakeep/pages/online_comic/pixiv_detail_shell.dart';
import 'package:picakeep/pages/online_comic/pixiv_detail_pager.dart';
import 'package:picakeep/pages/online_comic/pixiv_comments_section.dart';
import 'package:picakeep/pages/online_comic/local_favorite_actions.dart';
import 'package:picakeep/pages/online_common/waterfall_columns.dart';
import 'package:picakeep/pages/pixiv_local_detail_card.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:picakeep/tools/translations.dart';
import 'package:uuid/uuid.dart';

import 'local_search_page.dart';

// 提取为顶层纯函数，便于单元测试覆盖（不依赖 State/BuildContext）。
// LocalLibraryComicItem.id 返回内部拼接键 itemId（如
// "local_download::current_download::jm1228705"），不是真实来源ID；
// 真实ID存放在 originalId。取错字段会导致下面的 startsWith/正则校验必然失配，
// 误判为"缺少有效在线ID"（即使该记录本身ID合法）。
String resolveOnlineRawId(DownloadedItem comic) {
  return comic is LocalLibraryComicItem ? comic.originalId : comic.id;
}

// 历史遗留/异常路径的落库数据可能缺少 comicId（jm 前缀去除后为空或非纯数字），
// 直接放行会把空/非法 id 打到服务端，命中 jm_network.dart 的通用
// 'Empty data' 兜底，报错文案对用户毫无意义。返回 null 表示应拦截。
//
// 实现委托给 foundation/favorite_source_id.dart：来源层的
// `FavoriteData.loadComicInfo` 也要用同一套规则，口径只能有一份。
String? extractJmNumericId(String rawId) =>
    source_id_rules.extractJmNumericId(rawId);

String? extractNhentaiNumericId(String rawId) =>
    source_id_rules.extractNhentaiNumericId(rawId);

// 07号计划：旧四源（JM / picacg / nhentai / E-Hentai 原生下载行）的「更新信息」
// 能力判据（按 DownloadType）。提取为顶层纯函数便于单测；**89 §15 T8 起
// 「更新信息」菜单的可见性改用 `supportsLocalItemUpdateInfo(comic)`**（同时覆盖
// T2 归一后的 JS 源 / 内置源行与 Pixiv / Komiic 等 CustomDownloadedItem），
// 本函数语义保持不变（既有测试钉住；旧四源原生分支仍按它分流）。
//
// 为什么不把「JS 源」塞进本函数：自定义源条目的 DownloadType 恒为 `other`，
// 往这里加枚举值也命不中；「是否可更新」只能看数据自带的 sourceKey
// （`supportsLocalItemUpdateInfo` → `resolveLocalDetailUpdateInfoPlan`）。
bool supportsUpdateInfo(DownloadType type) {
  return type == DownloadType.jm ||
      type == DownloadType.picacg ||
      type == DownloadType.nhentai ||
      type == DownloadType.ehentai;
}

/// 还原条目对应的 [CustomDownloadedItem] 具体记录；不是自定义源条目时返回 null。
///
/// 为什么需要它：自定义源（Pixiv / Komiic / 拷贝漫画…）的 [DownloadType] 恒为
/// `other`（见 `CustomDownloadedItem.type`），**类型上无法区分来源**。可靠的身份
/// 只有数据自带的 `sourceKey`，而它在 managed 加载链路上藏在
/// `LocalLibraryComicItem.sourceRowJson`（download.db 该行的原始 json）里，
/// 必须先还原出具体子类才能读到 —— 与信息区的做法一致。
///
/// 名字被 3 个测试与既有调用方使用，实现已下沉到
/// `foundation/local_detail_recommendation.dart`（068），**勿在此处再写一份**。
CustomDownloadedItem? customDownloadedRecordOf(DownloadedItem comic) =>
    customDownloadedRecordOfItem(comic);

/// 本地条目所属的**在线源**；不是自定义源、或该源没注册进 [ComicSource] 时返回 null。
///
/// 大小写必须容错：下载/历史/收藏侧把 Komiic 写作 `'Komiic'`，而 [ComicSource.key]
/// 注册的是小写 `'komiic'`（见 `foundation/def.dart` 的 builtInSources 注释）。
/// 只按原样查会静默找不到源，症状就是"入口不显示"——正是本次要修的现象之一。
ComicSource? resolveLocalItemComicSource(DownloadedItem comic) {
  final key = customDownloadedRecordOf(comic)?.sourceKey.trim() ?? '';
  if (key.isEmpty) {
    return null;
  }
  final candidates = <String>{
    key,
    key.toLowerCase(),
    '${key[0].toUpperCase()}${key.substring(1)}',
  };
  for (final candidate in candidates) {
    final source = ComicSource.find(candidate);
    if (source != null) {
      return source;
    }
  }
  return null;
}

/// 自定义源条目在**源站**的 id（`comicPageBuilder` 唯一读取的字段）。
///
/// 优先用 `comicId`：下载器写入的就是源站 id（Pixiv = illustId、Komiic = 站内
/// comic id），它同时是收藏/历史侧"来源标识（target）"的既有口径
/// （见 `local_favorites.dart` 的 `_customFavoriteTarget`）。
///
/// 老记录可能没写 `comicId`，此时从下载 id 去源前缀（Pixiv 是 `pixiv{id}`、
/// Komiic 是 `komiic{id}`，两个前缀由 `OnlineDownloadTask.taskId` 定义）。
/// 两种都取不到则返回 null，调用方**必须拦截**，不能把空 id 打到服务端。
String? resolveLocalItemComicSourceId(DownloadedItem comic) {
  final record = customDownloadedRecordOf(comic);
  if (record == null) {
    return null;
  }
  final comicId = record.comicId.trim();
  if (comicId.isNotEmpty) {
    return comicId;
  }
  final rawId = record.id.trim();
  if (rawId.isEmpty) {
    return null;
  }
  final prefix = record.sourceKey.trim().toLowerCase();
  if (prefix.isNotEmpty && rawId.toLowerCase().startsWith(prefix)) {
    final stripped = rawId.substring(prefix.length).trim();
    if (stripped.isNotEmpty) {
      return stripped;
    }
  }
  return rawId;
}

/// 本地條目的站点锚点：优先 `CustomDownloadedItem.sourceKey`（venera 写回 /
/// JS 源等），否则由 [DownloadType] 反查（[sourceKeyForDownloadType]）。
///
/// 返回 null 表示没有可识别的站点（`other` / `favorite` 或空 key）→ 不生成候选，
/// 入口保持隐藏（与改造前「找不到源就不显示」一致）。
String? localDetailOnlineAnchorSourceKey(DownloadedItem comic) {
  final customKey = customDownloadedRecordOf(comic)?.sourceKey.trim() ?? '';
  if (customKey.isNotEmpty) {
    return customKey;
  }
  switch (comic.type) {
    case DownloadType.other:
    case DownloadType.favorite:
      return null;
    default:
      final key = sourceKeyForDownloadType(comic.type).trim();
      return key.isEmpty ? null : key;
  }
}

/// 本地详情页的「在线详情」候选链（89 §14.19）。
///
/// 与收藏 / 历史共用 [buildSourceOpenCandidates]：内置不可用（R18 隐藏 / 停用 /
/// 无实现）时按设置优先度尝试同站点 JS / 自定源，全部不可用时合并原因。
List<SourceOpenCandidate> buildLocalDetailOnlineCandidates(
  DownloadedItem comic,
) {
  final anchor = localDetailOnlineAnchorSourceKey(comic);
  if (anchor == null) {
    return const <SourceOpenCandidate>[];
  }
  // domain / typeValue 在显式锚点模式下不参与解释（见 buildSourceOpenCandidates
  // 的 anchorSourceKey 文档），传任意合法值即可。
  return buildSourceOpenCandidates(
    domain: SourceTypeDomain.favorite,
    typeValue: 0,
    sources: ComicSource.sources,
    settings: appdata.settings,
    anchorSourceKey: anchor,
  );
}

/// 按候选的**站点**归一在线作品 id（不同源标识形态不同，不能一套规则吃到老）。
///
/// - EH：先取下载记录 / 具体子类里的完整画廊链接（本地 id 只有 `gid-token`，
///   猜域名会把请求打到不存在的地址）；venera 写回的 `CustomDownloadedItem`
///   `comicId` 本身即完整链接。
/// - JM / NH：剥站点前缀取数字；Pixiv：剥 `pixiv` 前缀。
/// - 其余（picacg / komiic / JS 源）：作品 id 原文即有效。
String? resolveLocalDetailOnlineId(
  DownloadedItem comic,
  SourceOpenCandidate candidate,
) {
  final customRecord = customDownloadedRecordOf(comic);
  if (candidate.siteKey == 'ehentai') {
    final fromRecord = resolveEhGalleryLink(comic);
    if (fromRecord != null) return fromRecord;
    final raw = customRecord != null
        ? resolveLocalItemComicSourceId(comic)
        : resolveOnlineRawId(comic);
    return raw == null ? null : source_id_rules.normalizeEhGalleryLink(raw);
  }
  final raw = customRecord != null
      ? resolveLocalItemComicSourceId(comic)
      : resolveOnlineRawId(comic);
  final text = raw?.trim() ?? '';
  if (text.isEmpty) return null;
  switch (candidate.siteKey) {
    case 'jm':
      return extractJmNumericId(text);
    case 'nhentai':
      return extractNhentaiNumericId(text);
    case 'pixiv':
      return source_id_rules.extractPixivNumericId(text);
    default:
      return text;
  }
}

String _localDetailOnlineIdUnavailableReason(SourceOpenCandidate candidate) =>
    candidate.siteKey == 'ehentai'
        ? '该本地记录缺少有效的在线链接，无法查看在线详情'
        : '该本地记录缺少有效的在线ID，无法查看在线详情';

/// 本地详情「在线详情」候选链的决策结果：要么可打开（带可选提示），要么给出
/// 合并后的不可用原因。
class LocalDetailOnlineOpenResult {
  const LocalDetailOnlineOpenResult._({
    this.page,
    this.sourceKey,
    this.target,
    this.candidate,
    this.notice,
    this.unavailableReason,
  });

  final Widget? page;
  final String? sourceKey;

  /// 选中候选归一后的在线作品 id（内置 NH 探测等需要）。
  final String? target;

  /// 选中的候选（展示名 / 类别 / 站点），供降级提示等复用。
  final SourceOpenCandidate? candidate;

  final String? notice;
  final String? unavailableReason;

  bool get canOpen => page != null;
}

/// 走候选链决定「在线详情」打开什么（只读设置，不碰网络）。
///
/// 这里**不**做「本地下载优先」——调用方本身就是本地条目；本地详情页要知道的
/// 是「这条记录该用哪个在线源打开」，与收藏 / 历史打开链同一套候选语义。
///
/// [skipBuiltInSourceKeys] 非空时，候选链里这些内置源候选（按小写 sourceKey）
/// 视为不可用并跳过，继续尝试后续的同站候选——124 §124.12 的「内置 NH 探测
/// 失败 → 改走 JS 源」用它拿到降级候选，不改动候选链本身的排序 / 可用性语义。
LocalDetailOnlineOpenResult resolveLocalDetailOnlineOpen(
  DownloadedItem comic, {
  Set<String> skipBuiltInSourceKeys = const <String>{},
}) {
  final candidates = buildLocalDetailOnlineCandidates(comic);
  if (candidates.isEmpty) {
    return const LocalDetailOnlineOpenResult._(
      unavailableReason: '该本地记录缺少有效的在线ID，无法查看在线详情',
    );
  }
  final failures = <String>[];
  SourceOpenCandidate? r18BlockedBuiltIn;
  for (final candidate in candidates) {
    final unavailable = candidate.unavailableReason;
    if (unavailable != null) {
      failures.add(unavailable);
      if (candidate.r18Blocked) {
        r18BlockedBuiltIn ??= candidate;
      }
      continue;
    }
    if (candidate.isBuiltIn &&
        skipBuiltInSourceKeys.contains(candidate.sourceKey.toLowerCase())) {
      failures.add('${candidate.label}当前不可用');
      continue;
    }
    final source = ComicSource.find(candidate.sourceKey);
    if (source == null) {
      failures.add('${candidate.label}未安装');
      continue;
    }
    if (!source.isEnabled) {
      // 候选可用性已统一判过停用；这里只是防御（两次读之间状态可能变）。
      failures.add('「${source.name}」已停用，请先在漫画源管理中启用');
      continue;
    }
    final builder = source.comicPageBuilder;
    if (builder == null) {
      failures.add(candidate.isBuiltIn
          ? '该来源暂不支持打开在线详情'
          : '${candidate.label}暂不支持打开在线详情');
      continue;
    }
    final id = resolveLocalDetailOnlineId(comic, candidate);
    if (id == null || id.isEmpty) {
      failures.add(_localDetailOnlineIdUnavailableReason(candidate));
      continue;
    }
    final page = builder(CustomComic(
      comic.name,
      comic.subTitle,
      comic.localCoverPath ?? '',
      id,
      comic.tags,
      '',
      source.key,
    ));
    // 与收藏 / 历史同规则：普通降级不提示，R18 隐藏导致改用其它源时才提示。
    final notice = !candidate.isBuiltIn && r18BlockedBuiltIn != null
        ? r18FallbackNotice(r18BlockedBuiltIn, candidate)
        : null;
    return LocalDetailOnlineOpenResult._(
      page: page,
      sourceKey: source.key,
      target: id,
      candidate: candidate,
      notice: notice,
    );
  }
  return LocalDetailOnlineOpenResult._(
    unavailableReason: failures.isEmpty
        ? '该本地记录缺少有效的在线ID，无法查看在线详情'
        : failures.join('；'),
  );
}

/// 在线详情打开前的内置 NHentai 可用性探测（124 §124.12）。
///
/// 用户 2026-12-26 真机：内置 NH 未登录 → `nhentai.net/g/<id>/` 被 Cloudflare
/// challenge 拦下（403）；同一时间已登录的 JS 源 nhentai 的 API 200。候选链只按
/// 「启用 / R18 / 停用」判断，认为内置 NH 可用 → 直接进内置 NH 详情页 → 403
/// 报错。这里在真正打开**首选内置 nhentai** 之前，先用统一详情入口试一次
/// `getComicInfo`（与内置详情页同一个接口）：
/// - 成功 → 仍开内置（用户拍板：内置能用仍走内置）；
/// - 失败且候选链里存在**已安装并启用的同站 JS 源 nhentai** → 改开 JS 源，
///   并带 [nhentaiBuiltInFallbackNotice] 提示（不是 R18 文案）；
/// - 候选链里没有可用的同站 JS 源 → 不做探测、原样返回（错误仍由内置页展示）。
///
/// 只对首选是内置 `nhentai` 生效，不碰其它源；首选是 JS（JS 优先设置 / 内置
/// R18 隐藏 / 停用）时直接返回，与 [resolveLocalDetailOnlineOpen] 完全一致。
///
/// [detailFetcher] 是测试注入（替换统一详情入口的每源取数）；生产传 null →
/// 默认分派（内置 `NhentaiNetwork().getComicInfo`）。
Future<LocalDetailOnlineOpenResult> resolveLocalDetailOnlineOpenWithCheck(
  DownloadedItem comic, {
  OnlineComicDetailFetcher? detailFetcher,
}) async {
  final preferred = resolveLocalDetailOnlineOpen(comic);
  if (!preferred.canOpen || preferred.sourceKey != 'nhentai') return preferred;
  final target = preferred.target;
  if (target == null || target.isEmpty) return preferred;
  final jsFallback = resolveLocalDetailOnlineOpen(
    comic,
    skipBuiltInSourceKeys: const <String>{'nhentai'},
  );
  final jsSourceKey = jsFallback.sourceKey ?? '';
  // 没有同站 JS 源可降级时，不做额外探测（原行为：直接开内置页）。
  if (!jsFallback.canOpen || !isJsSourceKey(jsSourceKey)) return preferred;

  final probed = await fetchOnlineComicDetail(
    sourceKey: 'nhentai',
    target: target,
    detailFetcher: detailFetcher,
    // 用户主动点「在线详情」→ 必须反映站点当前状态（绕过 TTL 缓存）；失败
    // 结果不入缓存，成功时顺带写入统一详情缓存（内置详情页用的是同一接口）。
    useCache: false,
  );
  if (probed.isSuccess) return preferred;

  final blocked = preferred.candidate;
  final opened = jsFallback.candidate;
  LogManager.addLog(
    LogLevel.warning,
    'LocalComicDetailPage',
    '内置 nhentai 探测失败'
        '（${probed.errorMessage ?? probed.failureKind?.defaultMessage ?? '未知原因'}），'
        '改用同站 JS 源 $jsSourceKey（target=$target）',
  );
  return LocalDetailOnlineOpenResult._(
    page: jsFallback.page,
    sourceKey: jsFallback.sourceKey,
    target: jsFallback.target,
    candidate: opened,
    notice: blocked != null && opened != null
        ? nhentaiBuiltInFallbackNotice(blocked, opened)
        : '内置 Nhentai 当前不可用，已改用 JS 源「$jsSourceKey」打开',
  );
}

/// 该条目是否存在「能真正构造页面」的同站点候选（不看当前 R18 / 停用状态）。
///
/// 用于入口可见性：只要同站点有已注册实现且 id 可用就显示入口；当前不可用
/// （R18 未开 / 源停用）由点击后的候选链给出可读原因，**不在这里悄悄隐藏**，
/// 否则「内置源被 R18 隐藏 + JS 未装」时入口会无故消失（89 §14.19）。
bool localDetailOnlineHasOpenableSource(DownloadedItem comic) {
  for (final candidate in buildLocalDetailOnlineCandidates(comic)) {
    if (candidate.sourceKey.isEmpty) continue; // 说明性「未安装」候选
    final source = ComicSource.find(candidate.sourceKey);
    if (source == null || source.comicPageBuilder == null) continue;
    final id = resolveLocalDetailOnlineId(comic, candidate);
    if (id != null && id.isNotEmpty) return true;
  }
  return false;
}

/// 自定义源 / 内置源的「在线详情」页；当前候选链全部不可用时返回 null。
///
/// 统一走候选链（89 §14.19），因此 venera 写回的内置 NH 条目在 R18 未开、
/// JS 源可用时会打开 JS 源，而不是直接打内置 NH 被 403。`comicPageBuilder`
/// 只读作品 id，其余字段填空即可。
Widget? buildLocalItemOnlineComicPage(DownloadedItem comic) =>
    resolveLocalDetailOnlineOpen(comic).page;

/// 「在线详情」入口的可见性判据。
///
/// 四源（JM / picacg / nhentai / EH）沿用 [supportsUpdateInfo]：入口始终可见，
/// 当前不可用时点击给出合并原因（与改造前一致，不因 R18 开关隐藏入口）。
/// 其它来源按「候选链里是否存在可构造页面的同站点实现」判断：Pixiv / Komiic /
/// 有 JS 兜底的 venera 写回 NH 都可见，未注册的拷贝漫画 / 无站点信息条目不可见。
bool supportsVisitOnline(DownloadedItem comic) {
  return supportsUpdateInfo(comic.type) ||
     localDetailOnlineHasOpenableSource(comic);
}

/// 本地详情「更新信息」走统一详情（[fetchOnlineComicDetail]）的入参解析结果
/// （89 §15 T8）。
///
/// 旧四源（jm / picacg / nhentai / ehentai）的原生行仍走 `_onUpdateInfo` 原分支，
/// 不经过这里；这里服务 T2 归一后的 JS 源行与 venera 写回的内置源行
/// （[CustomDownloadedItem]，type 恒为 other）以及自定义源的已下载条目。
///
/// - [supported]：来源形态可识别（支持该入口）；未知来源 / 未归一的
///   `venera_import` 行 / 声明式源为 false（入口不显示）。
/// - [errorMessage] 非空：形态支持但当前不可用（JS 源未装 / 已停用 / 缺在线 id /
///   EH 缺完整链接）——点击时直接展示该原因，不发请求、不崩。
/// - [isReady]：可发请求（有归一后的 sourceKey + canonical target 且无错误）。
class LocalDetailUpdateInfoPlan {
  const LocalDetailUpdateInfoPlan._({
    required this.supported,
    this.sourceKey,
    this.target,
    this.errorMessage,
  });

  /// 来源形态不支持（不显示「更新信息」入口）。
  const LocalDetailUpdateInfoPlan.unsupported() : this._(supported: false);

  final bool supported;

  /// 统一详情入口接受的 sourceKey（内置 6 源小写 / JS `custom_js_<key>` 原样）。
  final String? sourceKey;

  /// 已按 `onlineDetailCanonicalTarget` 归一的 target。
  final String? target;

  /// 当前不可用的可读原因（如「JS 源「x」未安装」「已停用」「缺少在线ID」）。
  final String? errorMessage;

  bool get isReady =>
      supported &&
      errorMessage == null &&
      (sourceKey ?? '').isNotEmpty &&
      (target ?? '').isNotEmpty;
}

/// 把自定义源 / 归一后的内置源条目的 sourceKey 还原成 JS 源展示标签（裸 key）。
String _localUpdateInfoJsLabelOf(String rawSourceKey) {
  final jsKey = jsKeyOfSourceKey(rawSourceKey);
  if (jsKey != null) return jsKey;
  if (rawSourceKey.startsWith('custom_')) {
    return rawSourceKey.substring('custom_'.length);
  }
  return rawSourceKey;
}

/// 解析本地详情「更新信息」的统一详情入参（89 §15 T8；纯函数，便于单测）。
///
/// 规则：
/// 1. 来源只认条目自带的 `CustomDownloadedItem.sourceKey`（从 `sourceRowJson` 还原）：
///    - 内置 6 源（大小写不敏感）→ 小写常量；
///    - `custom_js_<key>` → 原样（保留 jsKey 大小写）；
///    - `custom_<key>`（venera 旧口径）→ 复用匹配侧的 `resolveVeneraDetailSourceKey`
///      归一（含 `_2` 碰撞回退），要求该 JS 源已安装；
///    - 其它（hitomi / htmanga / copy_manga / `venera_import` / 空）→ 不支持。
/// 2. 源未安装 / 已停用 → `supported=true` 但带可读 [LocalDetailUpdateInfoPlan.errorMessage]
///    （入口仍显示，点击给出原因；与在线详情候选链「不悄悄隐藏」口径一致）。
/// 3. target 优先取 `comicId`（EH 是完整画廊链接）；老记录缺 `comicId` 时非 JS 源回退
///    `resolveLocalItemComicSourceId` 剥前缀；JS 源绝不拿下载 id（`js_<hash>`）当作品 id。
///    最终经 `onlineDetailCanonicalTarget` 校验，非法 → 可读原因（缺在线 ID / EH 链接）。
///
/// [jsSourceInstalled] / [sourceEnabled] 可注入测试；默认查源注册表与启用状态。
LocalDetailUpdateInfoPlan resolveLocalDetailUpdateInfoPlan(
  DownloadedItem comic, {
  bool Function(String prefixedSourceKey)? jsSourceInstalled,
  bool Function(String detailSourceKey)? sourceEnabled,
}) {
  final record = customDownloadedRecordOf(comic);
  final rawSourceKey = record?.sourceKey.trim() ?? '';
  if (record == null || rawSourceKey.isEmpty) {
    return const LocalDetailUpdateInfoPlan.unsupported();
  }
  final lower = rawSourceKey.toLowerCase();
  String detailSourceKey;
  String jsLabel = '';
  if (veneraMatchBuiltInDetailSourceKeys.contains(lower)) {
    detailSourceKey = lower;
  } else if (isJsSourceKey(rawSourceKey)) {
    final installed = jsSourceInstalled ?? defaultVeneraJsSourceInstalled;
    final resolved = resolveVeneraDetailSourceKey(
      rawSourceKey,
      jsSourceInstalled: installed,
    );
    if (resolved == null) {
      final label = _localUpdateInfoJsLabelOf(rawSourceKey);
      return LocalDetailUpdateInfoPlan._(
        supported: true,
        errorMessage: 'JS 源「$label」未安装或不可用，请安装后在漫画源管理中启用',
      );
    }
    detailSourceKey = resolved;
    jsLabel = _localUpdateInfoJsLabelOf(rawSourceKey);
  } else if (rawSourceKey.startsWith('custom_')) {
    // `custom_<key>`（非 `custom_js_` 前缀）有两种身份：
    // - 已注册的声明式 / 自定源（其 ComicSource.key 就是 `custom_<key>`）——
    //   统一详情入口只支持内置 6 源 + JS 源，这类源不支持「更新信息」；
    // - venera 旧口径（`custom_<key>` 对应 JS 源 `custom_js_<key>`）——按匹配侧
    //   的 `resolveVeneraDetailSourceKey` 归一，未安装时给可读原因。
    if (ComicSource.find(rawSourceKey) != null) {
      return const LocalDetailUpdateInfoPlan.unsupported();
    }
    final installed = jsSourceInstalled ?? defaultVeneraJsSourceInstalled;
    final resolved = resolveVeneraDetailSourceKey(
      rawSourceKey,
      jsSourceInstalled: installed,
    );
    if (resolved == null) {
      final label = _localUpdateInfoJsLabelOf(rawSourceKey);
      return LocalDetailUpdateInfoPlan._(
        supported: true,
        errorMessage: 'JS 源「$label」未安装或不可用，请安装后在漫画源管理中启用',
      );
    }
    detailSourceKey = resolved;
    jsLabel = _localUpdateInfoJsLabelOf(rawSourceKey);
  } else {
    return const LocalDetailUpdateInfoPlan.unsupported();
  }

  // 源可用性：未注册按可用（运行早期 / 测试未装源表），已注册但停用 → 可读原因。
  final enabled = sourceEnabled ??
      (String key) {
        final source = ComicSource.find(key);
        return source == null || source.isEnabled;
      };
  if (!enabled(detailSourceKey)) {
    final source = ComicSource.find(detailSourceKey);
    final name =
        source?.name ?? (jsLabel.isNotEmpty ? jsLabel : detailSourceKey);
    final kind = isJsSourceKey(detailSourceKey) ? 'JS 源' : '内置源';
    return LocalDetailUpdateInfoPlan._(
      supported: true,
      sourceKey: detailSourceKey,
      errorMessage: '$kind「$name」已停用，请先在漫画源管理中启用',
    );
  }

  var rawTarget = record.comicId.trim();
  if (rawTarget.isEmpty && !isJsSourceKey(detailSourceKey)) {
    // 老记录缺 comicId：非 JS 源可从下载 id 剥源前缀（jm123 / nhentai123…）。
    rawTarget = resolveLocalItemComicSourceId(comic)?.trim() ?? '';
  }
  if (rawTarget.isEmpty) {
    return LocalDetailUpdateInfoPlan._(
      supported: true,
      sourceKey: detailSourceKey,
      errorMessage: '该本地记录缺少有效的在线ID，无法更新信息',
    );
  }
  final canonical = onlineDetailCanonicalTarget(detailSourceKey, rawTarget);
  if (canonical == null) {
    return LocalDetailUpdateInfoPlan._(
      supported: true,
      sourceKey: detailSourceKey,
      errorMessage: detailSourceKey == 'ehentai'
          ? '该本地记录缺少有效的在线链接，无法更新信息'
          : '该本地记录缺少有效的在线ID，无法更新信息',
    );
  }
  return LocalDetailUpdateInfoPlan._(
    supported: true,
    sourceKey: detailSourceKey,
    target: canonical,
  );
}

/// 本地详情「更新信息」入口是否可见（89 §15 T8）。
///
/// 旧四源沿用 [supportsUpdateInfo]（原语义不变，含旧测试断言）；其它条目看
/// [resolveLocalDetailUpdateInfoPlan] 的形态判定：JS 源（含未装 / 停用 / 缺 id
/// 的可读失败场景）与 venera 写回的内置源行可见，未知来源 / 未归一行为不可见。
/// 注意不把 JS 源塞进 `supportsUpdateInfo(DownloadType)`：那种条目 `type` 恒为
/// `other`，无法据此区分「可更新」与「其它 other」。
bool supportsLocalItemUpdateInfo(DownloadedItem comic) {
  if (supportsUpdateInfo(comic.type)) return true;
  return resolveLocalDetailUpdateInfoPlan(comic).supported;
}

/// 关联收藏条目的标签回退（89 §14.19）：下载行自身没有标签时的**只读**兜底。
///
/// 关联判据是 [LocalLibraryComicItem.aliases]（含 rawId、目录名、venera 写回键）
/// 与收藏条目 [FavoriteItem.candidateDownloadIds] 求交集；宁可不显示，也不拿
/// 别的作品 / 别的源的标签来冒充。
List<String> resolveLocalDetailFavoriteTagsFallback(
  DownloadedItem comic,
  Iterable<FavoriteItem> favorites,
) {
  if (comic is! LocalLibraryComicItem) return const <String>[];
  final aliases = <String>{
    for (final alias in comic.aliases)
      if (alias.trim().isNotEmpty) alias.trim(),
  };
  if (aliases.isEmpty) return const <String>[];
  for (final favorite in favorites) {
    final tags = _sanitizeLocalDetailFallbackTags(favorite.tags);
    if (tags.isEmpty) continue;
    if (favorite.candidateDownloadIds().any(aliases.contains)) {
      return tags;
    }
  }
  return const <String>[];
}

List<String> _sanitizeLocalDetailFallbackTags(Iterable<String> tags) {
  final result = <String>[];
  for (final raw in tags) {
    final tag = raw.trim();
    if (tag.isEmpty || result.contains(tag)) continue;
    result.add(tag);
  }
  return result;
}

/// 标签显示 / 翻译用的「来源类型」。
///
/// venera 写回的内置 EH/NH 条目 `comic.type` 恒为 `other`（[CustomDownloadedItem]），
/// 直接用会让标签既不按分类分组也不参与翻译；这里按锚点 sourceKey 还原成
/// EH/NH 的来源类型，其它情况原样返回（89 §14.19）。
DownloadType localDetailTagDisplaySource(DownloadedItem comic) {
  if (comic.type == DownloadType.nhentai ||
      comic.type == DownloadType.ehentai) {
    return comic.type;
  }
  switch (siteKeyOfSourceKey(localDetailOnlineAnchorSourceKey(comic) ?? '')) {
    case 'nhentai':
      return DownloadType.nhentai;
    case 'ehentai':
      return DownloadType.ehentai;
    default:
      return comic.type;
  }
}

/// 测试接缝：替换「关联收藏条目 tags」的读取（生产 `null` → 真实本地收藏库）。
typedef LocalDetailFavoriteTagsLoader =
    Future<List<String>> Function(DownloadedItem comic);

/// 「更新信息」写回 download 行元数据的测试接缝（89 §15 T8）。
///
/// widget 测试的 FakeAsync 里真实 sqlite 文件 IO 不会完成，必须注入同步完成的
/// 假写回；生产环境保持 `null` → [TrashManager.updateSourceDbRowMetadata]。
typedef LocalDetailUpdateInfoWriter = Future<bool> Function({
  required String sourceDbPath,
  required String sourceDbId,
  required String newTitle,
  required String newSubtitle,
  required String newJson,
});

/// 默认的收藏标签读取：收藏库未就绪时先 `ensureReady()`，再全量扫描收藏夹。
///
/// 只读、不改库；任何异常都吞掉（标签是锦上添花，绝不能拖垮详情页）。
Future<List<String>> defaultLocalDetailFavoriteTagsLoader(
  DownloadedItem comic,
) async {
  try {
    final manager = LocalFavoritesManager();
    if (!manager.isStorageReady) {
      await manager.ensureReady();
    }
    if (!manager.isStorageReady) return const <String>[];
    return resolveLocalDetailFavoriteTagsFallback(
      comic,
      manager.allComics().map((entry) => entry.comic),
    );
  } catch (_) {
    return const <String>[];
  }
}

// 07号计划：信息区渲染需要 works/actors/chineseTeam/categories/categorizedTags
// 这些具体子类字段，但 _comic 运行时大多是 LocalLibraryComicItem 包装层，其
// toJson() 不包含底层具体子类字段。用 sourceRowJson（download.db 该行原始
// json 列）还原出具体子类实例。parseDownloadedItemRecordJson 内部已经把
// jsonDecode/解析异常吞掉返回 null，这里再包一层显式判空/类型检查，确保
// 非 LocalLibraryComicItem 来源、或 sourceRowJson 为空/非法时都安全返回
// null，不能让信息区因为这个还原失败而崩掉或空白（调用方必须静默回退）。
//
// 名字被 3 个测试与既有调用方使用，实现已下沉到
// `foundation/local_detail_recommendation.dart`（068），**勿在此处再写一份**。
DownloadedItem? restoreConcreteDownloadedRecord(DownloadedItem comic) =>
    restoreConcreteDownloadedRecordOf(comic);

/// Restores an EH gallery's persisted canonical link without inventing a
/// domain from its `gid-token` local id. Both current flat and historical
/// nested JSON records are handled by [restoreConcreteDownloadedRecord].
String? resolveEhGalleryLink(DownloadedItem comic) {
  final record = comic is DownloadedGallery
      ? comic
      : comic is LocalLibraryComicItem
          ? restoreConcreteDownloadedRecord(comic)
          : null;
  if (record is! DownloadedGallery) {
    return null;
  }

  final link = record.link.trim();
  final uri = Uri.tryParse(link);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    return null;
  }
  const validHosts = {
    'e-hentai.org',
    'www.e-hentai.org',
    'exhentai.org',
    'www.exhentai.org',
  };
  if (!validHosts.contains(uri.host.toLowerCase()) ||
      !RegExp(r'^/g/\d+/[a-z0-9]+/?$', caseSensitive: false)
          .hasMatch(uri.path)) {
    return null;
  }
  return link;
}

/// 本地详情标签的显示值与源站原始值。
///
/// 搜索词默认（`appdata.localTagClickMode == 'zh'`）使用 [displayText]（译文）；
/// 「英文原文」模式使用 [rawValue]（缺省回退 [displayText]）。[rawText] 只
/// 保留源站原始文本，[rawNamespace] 只用于防御性剥掉残留的 `namespace:`
/// 前缀，二者都不参与搜索词拼接。
class LocalDetailTagDisplayValue {
  const LocalDetailTagDisplayValue({
    required this.displayText,
    required this.rawText,
    required this.rawValue,
    required this.rawNamespace,
  });

  final String displayText;

  /// 平铺记录中的完整原始文本；分类桶记录中与 [rawValue] 相同。
  final String rawText;

  /// 拆分后的原始源站值，不含 namespace。
  final String rawValue;

  /// 原始 namespace/分类桶名；没有 namespace 时为空字符串。
  final String rawNamespace;
}

/// 本地详情中一个来源感知的标签分类组。
class LocalDetailTagDisplayGroup {
  const LocalDetailTagDisplayGroup({
    required this.displayName,
    required this.rawNamespace,
    required this.values,
  });

  final String displayName;
  final String rawNamespace;
  final List<LocalDetailTagDisplayValue> values;
}

/// EH/NH 在线详情只在中文环境启用标签翻译；本地详情沿用这一来源边界。
bool shouldTranslateLocalDetailTags(
  DownloadType source,
  String languageCode,
) {
  return languageCode.trim().toLowerCase() == 'zh' &&
      (source == DownloadType.ehentai || source == DownloadType.nhentai);
}

/// 将本地保存的平铺标签或 NH 分类桶转换为详情页显示模型。
///
/// - EH/NH 平铺数据只按第一个冒号拆分，避免丢失 value 中的后续冒号。
/// - NH 有分类桶时优先使用分类桶，避免和历史 flat 标签重复。
/// - JM/Picacg 等非 EH/NH 来源保持 flat 标签原样，不套用 EH/NH 翻译表。
List<LocalDetailTagDisplayGroup> buildLocalDetailTagDisplayGroups({
  required DownloadType source,
  required Iterable<String> flatTags,
  Map<String, List<String>> categorizedTags = const <String, List<String>>{},
  required String languageCode,
}) {
  final translate = shouldTranslateLocalDetailTags(source, languageCode);

  LocalDetailTagDisplayValue buildValue({
    required String rawText,
    required String rawValue,
    required String rawNamespace,
  }) {
    final displayText = translate && rawNamespace.isNotEmpty
        ? tagTranslateWithNs(rawValue, rawNamespace)
        : rawValue;
    return LocalDetailTagDisplayValue(
      displayText: displayText,
      rawText: rawText,
      rawValue: rawValue,
      rawNamespace: rawNamespace,
    );
  }

  LocalDetailTagDisplayGroup buildGroup(
    String namespace,
    List<LocalDetailTagDisplayValue> values,
  ) {
    return LocalDetailTagDisplayGroup(
      displayName: namespace.isEmpty
          ? '标签'
          : (translate ? tagTranslateCategory(namespace) : namespace),
      rawNamespace: namespace,
      values: values,
    );
  }

  if (source != DownloadType.ehentai && source != DownloadType.nhentai) {
    final values = <LocalDetailTagDisplayValue>[];
    final seen = <String>{};
    for (final tag in flatTags) {
      final raw = tag.trim();
      if (raw.isEmpty || !seen.add(raw)) continue;
      values.add(LocalDetailTagDisplayValue(
        displayText: raw,
        rawText: raw,
        rawValue: raw,
        rawNamespace: '',
      ));
    }
    return values.isEmpty
        ? const <LocalDetailTagDisplayGroup>[]
        : [buildGroup('', values)];
  }

  final groupedValues = <String, List<LocalDetailTagDisplayValue>>{};
  final seen = <String>{};

  void addValue({
    required String rawText,
    required String rawValue,
    required String rawNamespace,
  }) {
    final text = rawText.trim();
    final value = rawValue.trim();
    final namespace = rawNamespace.trim();
    if (text.isEmpty || value.isEmpty) return;
    final identity = '$namespace\u0000$text';
    if (!seen.add(identity)) return;
    groupedValues
        .putIfAbsent(namespace, () => <LocalDetailTagDisplayValue>[])
        .add(buildValue(
          rawText: text,
          rawValue: value,
          rawNamespace: namespace,
        ));
  }

  final hasUsableCategorizedTags = source == DownloadType.nhentai &&
      categorizedTags.entries.any(
        (entry) =>
            entry.key.trim().isNotEmpty &&
            entry.value.any((value) => value.trim().isNotEmpty),
      );
  if (hasUsableCategorizedTags) {
    for (final entry in categorizedTags.entries) {
      final namespace = entry.key.trim();
      if (namespace.isEmpty) continue;
      for (final rawValue in entry.value) {
        final value = rawValue.trim();
        addValue(
          rawText: value,
          rawValue: value,
          rawNamespace: namespace,
        );
      }
    }
  } else {
    for (final tag in flatTags) {
      final raw = tag.trim();
      if (raw.isEmpty) continue;
      final separator = raw.indexOf(':');
      final namespace = separator < 0 ? '' : raw.substring(0, separator).trim();
      final value = separator < 0 ? raw : raw.substring(separator + 1).trim();
      addValue(
        rawText: raw,
        rawValue: value,
        rawNamespace: namespace,
      );
    }
  }

  return [
    for (final entry in groupedValues.entries)
      buildGroup(entry.key, entry.value),
  ];
}

/// Stable roles drive the local-detail order without depending on translated
/// labels such as "画师" or "语言".
enum LocalDetailInfoRole {
  id,
  creator,
  uploader,
  downloadTime,
  language,
  pageCount,
  sourceTime,
  normal,
}

const localDetailDownloadTimeLabel = '下载时间';

/// A local-detail information value with display text and optional raw source
/// values.
///
/// Search follows `appdata.localTagClickMode`: the default `'zh'` mode searches
/// [displayText] (the translation), while `'raw'` mode searches
/// [effectiveRawValue] with a fallback to [displayText]. [rawNamespace] is only
/// used to strip a leftover `namespace:` prefix in raw mode.
class LocalDetailInfoValue {
  const LocalDetailInfoValue({
    required this.displayText,
    this.rawTagSearchValue,
    this.rawValue,
    this.rawNamespace = '',
  });

  final String displayText;

  /// Legacy name retained for callers/tests that still provide the original
  /// flat tag. New source-aware groups should pass [rawValue] instead;
  /// [rawNamespace] is never appended to the search keyword.
  final String? rawTagSearchValue;

  /// Raw source value without its namespace (for example `foo bar`, not
  /// `artist:foo bar`). Used in `'raw'` mode; the default `'zh'` mode searches
  /// [displayText] instead.
  final String? rawValue;

  /// Original tag namespace; only used to strip a leftover `namespace:` prefix
  /// from [effectiveRawValue] in raw mode.
  final String rawNamespace;

  String? get effectiveRawValue => rawValue ?? rawTagSearchValue;
}

/// One titled information group in a local comic detail page.
class LocalDetailInfoGroup {
  const LocalDetailInfoGroup({
    required this.name,
    required this.values,
    this.isTagGroup = false,
    this.localizeName = true,
    this.role = LocalDetailInfoRole.normal,
    this.rawNamespace = '',
  });

  final String name;
  final List<LocalDetailInfoValue> values;
  final bool isTagGroup;
  final bool localizeName;
  final LocalDetailInfoRole role;

  /// The original tag namespace used to derive [role], never a translated
  /// display label. Values retain their individual namespace as well.
  final String rawNamespace;

  bool get hasDisplayValues =>
      values.any((value) => value.displayText.trim().isNotEmpty);
}

/// Classifies an original source namespace. Display labels are intentionally
/// not considered because translations and app locales are mutable.
LocalDetailInfoRole localDetailInfoRoleForNamespace(String rawNamespace) {
  switch (rawNamespace.trim().toLowerCase()) {
    case 'artist':
    case 'artists':
    case '画师':
    case '作者':
      return LocalDetailInfoRole.creator;
    case 'language':
    case 'languages':
    case '语言':
      return LocalDetailInfoRole.language;
    case 'page':
    case 'pages':
    case '页数':
      return LocalDetailInfoRole.pageCount;
    case 'time':
    case '时间':
    case 'uploaded':
      return LocalDetailInfoRole.sourceTime;
    default:
      return LocalDetailInfoRole.normal;
  }
}

bool _isLocalDetailSummaryRole(LocalDetailInfoRole role) {
  return role == LocalDetailInfoRole.pageCount ||
      role == LocalDetailInfoRole.language ||
      role == LocalDetailInfoRole.sourceTime;
}

/// Applies the fixed information hierarchy before rows are rendered.
///
/// The function is intentionally independent of widgets so that ordering and
/// missing-value behavior can be unit tested without a BuildContext.
List<LocalDetailInfoGroup> orderLocalDetailInfoGroups(
  Iterable<LocalDetailInfoGroup> groups,
) {
  final validGroups =
      groups.where((group) => group.hasDisplayValues).toList(growable: false);
  final result = <LocalDetailInfoGroup>[];

  void addRole(LocalDetailInfoRole role) {
    result.addAll(validGroups.where((group) => group.role == role));
  }

  addRole(LocalDetailInfoRole.id);
  addRole(LocalDetailInfoRole.creator);
  addRole(LocalDetailInfoRole.downloadTime);

  for (final group in validGroups) {
    if (group.role == LocalDetailInfoRole.id ||
        group.role == LocalDetailInfoRole.creator ||
        group.role == LocalDetailInfoRole.downloadTime ||
        _isLocalDetailSummaryRole(group.role)) {
      continue;
    }
    result.add(group);
  }

  for (final role in const [
    LocalDetailInfoRole.pageCount,
    LocalDetailInfoRole.language,
    LocalDetailInfoRole.sourceTime,
  ]) {
    addRole(role);
  }
  return result;
}

/// Converts ordered groups into visual rows. Ordinary groups occupy one row;
/// page count, language and source time share a single responsive Wrap row.
List<List<LocalDetailInfoGroup>> buildLocalDetailInfoRows(
  Iterable<LocalDetailInfoGroup> groups,
) {
  final rows = <List<LocalDetailInfoGroup>>[];
  final summaryGroups = <LocalDetailInfoGroup>[];
  for (final group in orderLocalDetailInfoGroups(groups)) {
    if (_isLocalDetailSummaryRole(group.role)) {
      summaryGroups.add(group);
    } else {
      rows.add([group]);
    }
  }
  if (summaryGroups.isNotEmpty) {
    rows.add(summaryGroups);
  }
  return rows;
}

/// Counts the readable local image files recorded for every episode.
///
/// The scanner may surface a root `cover.*` file alongside page files; it is
/// artwork for the detail header rather than a readable page. Repeated paths
/// are also counted once because they refer to the same on-disk image.
int countLocalComicPageFiles(Map<int, Iterable<String>> episodeFiles) {
  final seenPaths = <String>{};
  var count = 0;
  for (final files in episodeFiles.values) {
    for (final file in files) {
      final normalized = file.trim().replaceAll('\\', '/');
      if (normalized.isEmpty ||
          _isLocalDetailCoverPath(normalized) ||
          !seenPaths.add(normalized)) {
        continue;
      }
      count++;
    }
  }
  return count;
}

bool _isLocalDetailCoverPath(String normalizedPath) {
  final fileName = normalizedPath.split('/').last.toLowerCase();
  return RegExp(r'^cover\.(?:jpe?g|png|webp)$').hasMatch(fileName);
}

/// Resolves the displayed local page count without treating online totals as
/// authoritative. EH and legacy NH have the only explicit fallback paths.
int? resolveLocalDetailPageCount({
  required DownloadType source,
  required Map<int, Iterable<String>> episodeFiles,
  int? ehFallbackPageCount,
  Iterable<String> nhSourcePageValues = const <String>[],
}) {
  if (source != DownloadType.jm &&
      source != DownloadType.ehentai &&
      source != DownloadType.nhentai &&
      source != DownloadType.picacg) {
    return null;
  }

  final localPageCount = countLocalComicPageFiles(episodeFiles);
  if (localPageCount > 0) {
    return localPageCount;
  }

  if (source == DownloadType.ehentai &&
      ehFallbackPageCount != null &&
      ehFallbackPageCount > 0) {
    return ehFallbackPageCount;
  }

  if (source == DownloadType.nhentai) {
    for (final value in nhSourcePageValues) {
      final normalized = value.trim();
      if (!RegExp(r'^\d+$').hasMatch(normalized)) {
        continue;
      }
      final parsed = int.tryParse(normalized);
      if (parsed != null && parsed > 0) {
        return parsed;
      }
    }
  }
  return null;
}

String formatLocalDetailDateTime(DateTime time) {
  return '${time.year}-${time.month.toString().padLeft(2, '0')}-${time.day.toString().padLeft(2, '0')} ${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
}

/// Formats an upstream timestamp while leaving human-readable source strings
/// (for example, "7 months ago") unchanged.
String? formatLocalDetailSourceTime(String? sourceTime) {
  final raw = sourceTime?.trim();
  if (raw == null || raw.isEmpty) {
    return null;
  }
  final parsed = DateTime.tryParse(raw);
  return parsed == null ? raw : formatLocalDetailDateTime(parsed.toLocal());
}

class LocalComicDetailPage extends StatefulWidget {
  final DownloadedItem comic;

  /// 测试接缝（068）：非 null 时 `_loadLocalItems` **直接用它**，不再走
  /// `LocalLibraryManager().getAll()` / 远程拉取。
  ///
  /// 为什么需要它：`getAll()` 包含 sqlite / 路径 / 权限等真实 IO，widget 测试
  /// 不可控；把管理器改成可注入单例会波及 10+ 条既有用例（见 068 §9 R6）。
  /// 生产环境保持 `null`。
  @visibleForTesting
  final List<DownloadedItem>? debugLocalItems;

  /// 测试接缝（89 §14.19）：替换「关联收藏条目 tags」的读取，避免 widget 测试
  /// 触碰真实收藏库 IO。生产环境保持 `null`（走
  /// [defaultLocalDetailFavoriteTagsLoader]）。
  @visibleForTesting
  final LocalDetailFavoriteTagsLoader? debugFavoriteTagsLoader;

  /// 测试接缝（89 §15 T8）：「更新信息」统一详情路径的取数注入（不联网）。
  /// 生产环境保持 `null` → [fetchOnlineComicDetail] 默认分派。
  @visibleForTesting
  final OnlineComicDetailFetcher? debugOnlineComicDetailFetcher;

  /// 测试接缝（89 §15 T8）：「更新信息」写回 download 行的注入（避免 widget
  /// 测试的真实 sqlite IO 在 FakeAsync 下挂起）。生产环境保持 `null`。
  @visibleForTesting
  final LocalDetailUpdateInfoWriter? debugUpdateSourceDbRowMetadata;

  const LocalComicDetailPage({
    super.key,
    required this.comic,
    this.debugLocalItems,
    this.debugFavoriteTagsLoader,
    this.debugOnlineComicDetailFetcher,
    this.debugUpdateSourceDbRowMetadata,
  });

  @override
  State<LocalComicDetailPage> createState() => _LocalComicDetailPageState();
}

class _LocalRecommendation {
  const _LocalRecommendation({
    required this.item,
    required this.score,
    required this.reason,
  });

  final DownloadedItem item;
  final double score;
  final String reason;
}

/// 07号计划"更新信息"拉取结果的统一载体。三源 `getComicInfo` 返回类型互不
/// 相同（JmComicInfo/PicacgComicItem/NhentaiComic），用这个小包装收敛成单一
/// 返回类型，方便 `_onUpdateInfo` 用同一套 await/校验流程处理三个分支，
/// 避免为每个来源单独写一套几乎相同的成功/失败判断代码。
class UpdateInfoFetchResult {
  const UpdateInfoFetchResult._({
    this.jmData,
    this.picacgData,
    this.nhentaiData,
    this.ehentaiData,
    this.onlineDetail,
    this.errorMessage,
  });

  factory UpdateInfoFetchResult.jm(JmComicInfo data) =>
      UpdateInfoFetchResult._(jmData: data);

  factory UpdateInfoFetchResult.picacg(PicacgComicItem data) =>
      UpdateInfoFetchResult._(picacgData: data);

  factory UpdateInfoFetchResult.nhentai(NhentaiComic data) =>
      UpdateInfoFetchResult._(nhentaiData: data);

  factory UpdateInfoFetchResult.ehentai(Gallery data) =>
      UpdateInfoFetchResult._(ehentaiData: data);

  /// 统一详情（89 §15 T8）：JS 源 / 归一后的内置源行走 [fetchOnlineComicDetail]。
  factory UpdateInfoFetchResult.online(OnlineComicDetail detail) =>
      UpdateInfoFetchResult._(onlineDetail: detail);

  factory UpdateInfoFetchResult.failure(String message) =>
      UpdateInfoFetchResult._(errorMessage: message);

  final JmComicInfo? jmData;
  final PicacgComicItem? picacgData;
  final NhentaiComic? nhentaiData;
  final Gallery? ehentaiData;
  final OnlineComicDetail? onlineDetail;
  final String? errorMessage;
}

/// 用统一详情覆盖 [CustomDownloadedItem] 的来源元数据（89 §15 T8）。
///
/// 覆盖字段（与 [CustomDownloadedItem.toJson] 口径对齐）：
/// - `name` ← `detail.title`（空 → 保留原值）；
/// - `subTitle` ← `detail.author`（CustomDownloadedItem 的 `subTitle` 是作者展示位，
///   见 `download_author_resolver.resolveDownloadedRowAuthor`）；author 空则回退
///   `detail.subTitle`，再空保留原值；
/// - `tags` ← `sanitizeFavoriteTags(detail.tags)`（清洗为空 → 保留原值）；
/// - `cover` ← `detail.coverUrl`（空 → 保留原值）；
/// - `uploader` ← `detail.uploader`（空 → 保留原值）；
/// - `pageCount` ← `detail.pageCount`（null / <=0 → 保留原值）。
///
/// 结构 / 身份字段（`id` / `sourceKey` / `sourceName` / `comicId` / `chapters` /
/// `downloadedEps` / `comicSize` / `installationId` / `width` / `height` /
/// `authorId`）原样保留：更新信息不改本地下载结构、不改来源身份。
/// 详情没带来任何新值也返回按原值构造的记录（写回幂等，不误报失败）。
CustomDownloadedItem buildUpdatedCustomDownloadedRecord(
  CustomDownloadedItem existing,
  OnlineComicDetail detail,
) {
  final title = detail.title?.trim() ?? '';
  final author = detail.author?.trim() ?? '';
  final subTitle = detail.subTitle?.trim() ?? '';
  final nextSubTitle = author.isNotEmpty
      ? author
      : (subTitle.isNotEmpty ? subTitle : existing.subTitle);
  final cleanedTags = sanitizeFavoriteTags(detail.tags);
  final cover = detail.coverUrl?.trim() ?? '';
  final uploader = detail.uploader?.trim() ?? '';
  final detailPageCount = detail.pageCount;
  final nextPageCount = (detailPageCount != null && detailPageCount > 0)
      ? detailPageCount
      : existing.pageCount;
  return CustomDownloadedItem(
    installationId: existing.installationId,
    comicSize: existing.comicSize,
    downloadedEps: existing.downloadedEps,
    chapters: existing.chapters,
    id: existing.id,
    name: title.isNotEmpty ? title : existing.name,
    subTitle: nextSubTitle,
    tags: cleanedTags.isNotEmpty ? cleanedTags : existing.tags,
    sourceKey: existing.sourceKey,
    sourceName: existing.sourceName,
    cover: cover.isNotEmpty ? cover : existing.cover,
    comicId: existing.comicId,
    width: existing.width,
    height: existing.height,
    pageCount: nextPageCount,
    authorId: existing.authorId,
    uploader: uploader.isNotEmpty ? uploader : existing.uploader,
  );
}

/// 07号计划的核心覆盖契约，提取为顶层纯函数便于不依赖真实网络请求做单元测试：
/// 用 [fetchResult] 里拉到的新元数据整体覆盖 [existing]（旧的具体子类实例），
/// 构造出一个新的具体子类实例。
///
/// 契约（对应计划"覆盖策略"与"覆盖字段范围"）：
/// - 整体覆盖，不做字段级 merge：新值直接替换旧值，即使新值为空也照样替换。
/// - 只覆盖"来源元数据标签"字段（作者/标签/以及各源特有分类），不覆盖
///   ID/时间/页数——因此这里不去处理 comicId/directory/size 之外的结构性字段，
///   调用方（`_applyUpdateInfoOverwrite`）在拿到返回值后还会再顶一层
///   `updated.time = existing.time`，确保"下载时间"语义不被在线的"上传时间"覆盖。
/// - [existing] 的具体类型与 [fetchResult] 携带的数据源类型不匹配时返回 null
///   （理论上不应该发生，因为来源类型在拉取分支时已经按 `comic.type` 分流；
///   保守起见拒绝写入而不是猜测转换）。
DownloadedItem? buildUpdatedDownloadedRecord(
  DownloadedItem existing,
  UpdateInfoFetchResult fetchResult,
) {
  try {
    final onlineDetail = fetchResult.onlineDetail;
    if (onlineDetail != null && existing is CustomDownloadedItem) {
      return buildUpdatedCustomDownloadedRecord(existing, onlineDetail);
    }
    if (fetchResult.jmData != null && existing is DownloadedJmComic) {
      final data = fetchResult.jmData!;
      return DownloadedJmComic(
        comicId: existing.comicId,
        name: existing.name,
        author: data.authors.join(', '),
        size: existing.size,
        downloadedChapters: existing.downloadedChapters,
        epNames: existing.epNames,
        tagList: data.tags,
        works: data.works,
        actors: data.actors,
      );
    }
    if (fetchResult.picacgData != null && existing is DownloadedComic) {
      final data = fetchResult.picacgData!;
      return DownloadedComic(
        comicId: existing.comicId,
        title: existing.title,
        author: data.author,
        description: existing.description,
        thumbUrl: existing.thumbUrl,
        chapters: existing.chapters,
        downloadedChapters: existing.downloadedChapters,
        size: existing.size,
        tagList: data.tags,
        chineseTeam: data.chineseTeam,
        categories: data.categories,
        sourceTime: data.updatedAt,
      );
    }
    if (fetchResult.nhentaiData != null && existing is NhentaiDownloadedComic) {
      final data = fetchResult.nhentaiData!;
      final flatTags = data.tags.values.expand((v) => v).toList();
      return NhentaiDownloadedComic(
        comicID: existing.comicID,
        title: existing.title,
        size: existing.size,
        cover: existing.cover,
        tagList: flatTags,
        categorizedTags: data.tags,
      );
    }
    if (fetchResult.ehentaiData != null && existing is DownloadedGallery) {
      final data = fetchResult.ehentaiData!;
      return DownloadedGallery(
        galleryTitle: existing.galleryTitle,
        subtitle: existing.subtitle,
        uploader: data.uploader,
        link: existing.link,
        coverPath: existing.coverPath,
        size: existing.size,
        tagList: data.toBrief().tags,
        sourceTime: data.time,
        pageCount: existing.pageCount,
      );
    }
    return null;
  } catch (_) {
    return null;
  }
}

/// Builds the keyword used when a local-detail information value is searched.
///
/// **契约变更（2026-12-02，32 号计划 §13）**：旧行为对 EH/NH 拼
/// `namespace:"value"`（如 `character:"mari iochi"`），已被本需求**显式推翻**。
/// 现在统一只用标签字段本身：不带 namespace、不带引号；EH/NH 与其它源无差别。
///
/// [preferTranslated] 为 true（默认）时按用户设置填中文译文（[displayText]）；
/// 为 false 时填英文原文（[rawValue]，缺省回退 [displayText]）。
///
/// [rawValue] 通常是不含 namespace 的值；旧调用方可能传扁平形式
/// （`namespace:value`），这里会防御性剥掉一层前缀，避免原文模式搜出
/// `character:mari iochi` 这种带前缀词。
String buildLocalInfoSearchKeyword({
  required String displayText,
  String? rawValue,
  String rawNamespace = '',
  bool preferTranslated = true,
}) {
  var raw = (rawValue ?? displayText).trim();
  if (raw.isEmpty) return '';
  if (preferTranslated) {
    return displayText.trim(); // 译文；不带 namespace、不带引号
  }
  final prefix = rawNamespace.trim().toLowerCase();
  if (prefix.isNotEmpty && raw.toLowerCase().startsWith('$prefix:')) {
    raw = raw.substring(prefix.length + 1).trim();
  }
  return raw; // 原文；不带 namespace、不带引号
}

class _LocalComicDetailPageState extends State<LocalComicDetailPage> {
  final _scrollController = ScrollController();
  final _remoteDataSource = const RemoteLibraryDataSource();
  final List<DownloadedItem> _localItems = [];
  late DownloadedItem _comic;

  /// 关联收藏条目的标签回退（89 §14.19）：下载行自身没有标签时显示，只读。
  ///
  /// 与 [_favoriteFallbackTagsForId] 一起保存，避免页面复用 / `_comic` 被刷新后
  /// 把上一个条目的标签贴到当前条目上。
  List<String> _favoriteFallbackTags = const <String>[];
  String? _favoriteFallbackTagsForId;

  bool _reverseEpsOrder = false;
  bool _showFullEps = false;
  bool _showAppbarTitle = false;
  bool _isDeleteOperationRunning = false;
  int _deleteProgressCurrent = 0;
  int _deleteProgressTotal = 0;
  String _deleteProgressActionLabel = '';
  int _recommendationPage = 0;
  double _bottomPullDistance = 0;

  // 07号计划"更新信息"：网络拉取进行中标记，用于按钮置灰等待反馈。
  bool _isUpdatingInfo = false;
  /// 124 §124.12：「在线详情」正在探测内置 NHentai 是否可用（未登录会被 CF 403
  /// challenge）；期间禁用按钮防重复触发，图标换成沙漏提示等待。
  bool _isCheckingOnline = false;

  // 异步解析出的封面路径：本地项首帧可能 episodeFiles 为空、localCoverPath 为 null
  // （图集 / 本地扫描项按需补全），由 LocalLibraryManager 的共享异步入口补全。
  String? _resolvedCoverPath;
  List<PixivLocalPage> _pixivPages = const [];
  List<PixivDetailImage> _pixivImages = const [];
  bool _pixivImagesLoading = false;
  String? _pixivImageError;
  bool _pixivFavoriteBusy = false;
  bool _pixivExportBusy = false;
  StreamSubscription<List<FavGroup>>? _pixivFavoriteChanges;

  // 推荐结果缓存：_buildRecommendations() 对全库做正则相似度+排序，开销大
  // （profile 实测单次 ~150ms）。原先放在 build() 里每次 setState 都重算，
  // 导致下滑切标题/进入/退出详情页掉帧。改为缓存，仅当依赖变化时重算。
  // 依赖 = _comic 实例 + 推荐模式设置 + **当前条目的来源 scope**（068）；
  // _localItems 内容变化时走 _invalidateRecommendations()（唯一失效入口）。
  List<_LocalRecommendation>? _recommendationsCache;
  DownloadedItem? _recCacheComic;
  String? _recCacheMode;

  /// 缓存键里的一环（068）：当前条目的 scope 字符串（`kind:sourceKey`）。
  ///
  /// 为什么缓存键必须带它：`_comic` 实例与模式都没变、但条目来源被改写
  /// （重新扫描、远程 detail 回填）时，旧结果已不符合同源过滤。把 scope 放进
  /// 键里，与过滤判据用的是**同一个值**，两处不会各算一次。
  String? _recCacheScope;

  /// `_scopeOf` 的记忆表（068）：`_scopeKeyOf(item)` → scope。
  ///
  /// `isPixivDownloadRecord` 对本地条目要 `jsonDecode(sourceRowJson)`，而推荐在
  /// mode 切换 / 翻页 / 每次 build 都会被读；不记忆会重复解码上千条。
  /// 生命周期与 `_recommendationsCache` **同生共死**：
  /// 只允许 `_invalidateRecommendations()` 清它。
  final Map<String, LocalDetailRecommendationScope> _scopeCache = {};

  static const _recommendationPageSize = 10;
  late final String _untranslatedTagOperationId =
      'local-detail-${const Uuid().v4()}';

  @override
  void initState() {
    super.initState();
    _comic = widget.comic;
    unawaited(_loadFavoriteTagsFallback());
    if (PixivLocalIdentity.fromItem(_comic) != null) {
      unawaited(_loadPixivPages());
      _pixivFavoriteChanges =
          LocalFavoritesManager().allFoldersStream.listen((_) {
        if (mounted) setState(() {});
      });
    }
    unawaited(_observeUntranslatedTags(_comic));
    _scrollController.addListener(_handleScroll);
    _loadRemoteDetailIfNeeded();
    _loadLocalItems();
    _resolveCoverIfNeeded();
    unawaited(_refreshTagTranslationsWhenReady());
  }

  Future<void> _observeUntranslatedTags(DownloadedItem item) async {
    final concrete = restoreConcreteDownloadedRecord(item) ?? item;
    if (concrete.type != DownloadType.ehentai &&
        concrete.type != DownloadType.nhentai) {
      return;
    }
    try {
      if (!tagTranslationsReady) {
        try {
          await loadTagTranslations();
        } catch (_) {
          // The collector keeps a bounded observation queue until retry.
        }
      }
      final categorized = concrete is NhentaiDownloadedComic
          ? concrete.categorizedTags
          : const <String, List<String>>{};
      final comicId =
          concrete is NhentaiDownloadedComic ? concrete.comicID : concrete.id;
      await UntranslatedTagCoordinator.instance.observe(
        UntranslatedTagObservation(
          source: concrete.type == DownloadType.ehentai ? 'ehentai' : 'nhentai',
          comicId: comicId,
          operationId: _untranslatedTagOperationId,
          context: 'local-detail',
          flat: concrete.tags,
          categorized: categorized,
        ),
      );
    } catch (_) {
      // Tag collection must never block or break local detail loading.
    }
  }

  Future<void> _loadPixivPages() async {
    setState(() {
      _pixivImagesLoading = true;
      _pixivImageError = null;
    });
    try {
      final pages = await loadPixivLocalPages(_comic);
      if (!mounted) return;
      setState(() {
        _pixivPages = pages;
        _pixivImages = [
          for (final page in pages)
            PixivDetailImage(
              key: page.key,
              provider: page.provider,
              aspectRatio: page.aspectRatio,
              aspectRatioKnown: false,
              onRead: () => _onRead(ep: page.ep, page: page.page),
            )
        ];
        _pixivImagesLoading = false;
        _pixivImageError = pages.isEmpty ? '未找到可读取的本地图片' : null;
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _pixivImagesLoading = false;
          _pixivImageError = '读取本地图片失败：$error';
        });
      }
    }
  }

  Future<void> _pixivFavorite(
      {DownloadedItem? item, bool manage = false}) async {
    if (_pixivFavoriteBusy) return;
    final target = item ?? _comic;
    final identity = PixivLocalIdentity.fromItem(target);
    final favorite =
        identity?.favorite(target, coverPath: identity.record.cover);
    if (identity == null || favorite == null) {
      _showMessage('本地记录缺少有效 Pixiv 作品 ID，无法收藏');
      return;
    }
    setState(() => _pixivFavoriteBusy = true);
    try {
      final folder = PixivDetailSessionScope.favoriteFolderOf(context);
      final folders = pixivLocalFavoriteFolders(target);
      if (!manage &&
          item == null &&
          folder != null &&
          folders.contains(folder)) {
        // 必须等持久完成再提示：这是取消收藏，提前报成功会让重启后关系复活。
        await removePixivLocalFavoriteFromFolder(target, folder);
        if (pixivLocalFavoriteFolders(target).contains(folder)) {
          throw StateError('收藏关系未能移除');
        }
        App.notifyLocalDataChanged(invalidateCoverResolution: false);
        if (!mounted) return;
        showOperationFeedback(context, '已取消此收藏夹中的本地收藏',
            kind: OperationFeedbackKind.localFavorite, favoriteTarget: false);
        return;
      } else {
        final result = await showLocalFavoriteFolders(context, favorite,
            identityAliases: identity.aliases(target));
        if (result != null) {
          if (mounted) showLocalFavoriteResultFeedback(context, result);
          if (result.addedRelations > 0 ||
              result.removedRelations > 0 ||
              result.createdFolders.isNotEmpty) {
            App.notifyLocalDataChanged(invalidateCoverResolution: false);
          }
        }
      }
    } catch (error) {
      if (mounted) {
        showOperationFeedback(context, '本地收藏操作失败，请重试',
            kind: OperationFeedbackKind.localFavorite,
            status: OperationFeedbackStatus.failed);
      }
    } finally {
      if (mounted) setState(() => _pixivFavoriteBusy = false);
    }
  }

  Future<void> _exportPixiv({bool manifestOnly = false}) async {
    if (_pixivExportBusy) return;
    setState(() => _pixivExportBusy = true);
    try {
      final request = await DownloadExportRequestFactory.fromItem(_comic,
          fallbackPath: _comic.directory);
      if (!mounted) return;
      // 导出偏好（默认字段 + 样式）走 SharedPreferences，不占 settings 227 槽。
      final prefs = await readDownloadExportPreferences();
      if (!mounted) return;
      await Navigator.of(context).push<void>(MaterialPageRoute(
          builder: (_) => manifestOnly
              ? DownloadExportFieldConfigPage(
                  requests: [request],
                  initialFields: prefs.defaultFields,
                  style: prefs.style)
              : DownloadExportProgressPage(
                  requests: [request],
                  fields: DownloadExportFieldConfiguration.compact(),
                  includeContent: true,
                  style: prefs.style)));
    } catch (error) {
      if (mounted) _showMessage('无法准备导出：$error');
    } finally {
      if (mounted) setState(() => _pixivExportBusy = false);
    }
  }

  Future<void> _openPixivLocalBlock(
          DownloadedItem item, Iterable<DownloadedItem> items) =>
      openLocalPixivDetail(context, item,
          items: items, scope: PixivDetailScope.related);

  /// 推荐条目的**统一点击路由**（068 §5.1 第 7 条）。
  ///
  /// 这是「按来源分流」的**唯一决策点**：Pixiv 条目恒进
  /// `PixivDetailPager`（`scope: related`，能左右滑、不丢会话），其余进
  /// `LocalComicDetailPage`。
  ///
  /// ⚠️ 它同时是候选集过滤之外的**第二道保险**：过滤之后本不该再出现跨源条目，
  /// 但 `openLocalPixivDetail` 对非 Pixiv 条目有「静默降级成漫画详情」的兜底
  /// （`pixiv_detail_pager.dart:37-40`）。既然能在这里先判一次，就不要把那个
  /// 错误暴露给兜底分支（它还会把整个 `PixivDetailScope.related` 分页会话丢掉）。
  ///
  /// [pool] 必须调用方传**当前页切片**，**禁止**传 `_localItems`（全库、含所有
  /// 来源）—— 那等于把串源入口重新打开。
  void _openLocalRecommendation(
      DownloadedItem item, List<DownloadedItem> pool) {
    if (PixivLocalIdentity.fromItem(item) != null) {
      final pixiv = [
        for (final value in pool)
          if (PixivLocalIdentity.fromItem(value) != null) value
      ];
      openLocalPixivDetail(context, item,
          items: pixiv, scope: PixivDetailScope.related);
      return;
    }
    App.pushInner(() => LocalComicDetailPage(comic: item));
  }

  Widget _buildPixivLocalAuthor(PixivLocalIdentity identity) {
    final name = _recommendationAuthor(_comic);
    final uid = identity.record.authorId;
    final works = uid == null || uid.isEmpty
        ? <DownloadedItem>[]
        : _localItems
            .where((item) =>
                item.id != _comic.id &&
                PixivLocalIdentity.fromItem(item)?.record.authorId == uid)
            .toList();
    final destination = PixivAuthorDestination.fromDownloadedItem(_comic);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          CircleAvatar(
              radius: 20,
              child: Text(name.isEmpty ? '?' : name.characters.first)),
          const SizedBox(width: 12),
          Expanded(
              child: Text(name.isEmpty ? '未知作者' : name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium)),
          TextButton(
            onPressed: works.isEmpty
                ? () => _showMessage(
                    uid == null || uid.isEmpty ? '本地记录缺少作者 ID' : '本地暂无该作者其它作品')
                : () => _openPixivLocalBlock(works.first, works),
            child: const Text('作者作品'),
          ),
        ]),
        if (works.isNotEmpty) ...[
          const SizedBox(height: 12),
          LayoutBuilder(
              builder: (context, constraints) => SizedBox(
                    height: constraints.maxWidth / 3 * 1.35,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: works.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 8),
                      itemBuilder: (context, index) => SizedBox(
                          width: (constraints.maxWidth - 16) / 3,
                          child: PixivLocalDetailCard(
                              item: works[index],
                              compact: true,
                              onTap: () =>
                                  _openPixivLocalBlock(works[index], works),
                              onFavorite: () => _pixivFavorite(
                                  item: works[index], manage: true))),
                    ),
                  )),
        ],
        if (destination != null) ...[
          const SizedBox(height: 8),
          Center(
              child:
                  PixivAuthorLink(destination: destination, authorName: name)),
        ],
      ]),
    );
  }

  List<Widget> _buildPixivLocalRelated(
      List<_LocalRecommendation> recommendations, int total) {
    if (normalizeLocalDetailRecommendationMode(
            appdata.settings[localDetailRecommendationSettingIndex]) ==
        '5') {
      return const [];
    }
    final config = readComicTileDisplaySettings().recommendTags;
    final items =
        recommendations.map((value) => value.item).toList(growable: false);
    // 渲染层兜底断言（068）：候选已在 `_buildPixivLocalDetail` 按 identity 收敛，
    // 这里**不再重复过滤**。两层各自演进会让「哪里过滤的」变模糊，所以只用
    // debug 断言把契约钉住。
    assert(items.every((item) => PixivLocalIdentity.fromItem(item) != null),
        '相关作品只接受 PixivLocalIdentity != null 的条目；越界说明上层 scope 过滤被改坏');
    return [
      SliverToBoxAdapter(
          child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 24, 16, 12),
              child: Row(children: [
                const SizedBox(width: 48),
                Expanded(
                    child: Text('相关作品',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.titleLarge)),
                IconButton(
                    tooltip: '推荐设置',
                    onPressed: _showRecommendationSettings,
                    icon: const Icon(Icons.tune)),
              ]))),
      if (items.isEmpty)
        SliverToBoxAdapter(
            child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text('暂无可推荐的本地插画'.tl))),
      SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          sliver: KeyedSubtree(
            // 067 P1：顺序 Key 让"下一组推荐"替换条目后整组重建，避免 masonry
            // 的列高缓存（按 child index 对齐）留下空洞。
            //
            // ⚠️ 与 068（本地详情推荐按来源隔离）同文件同函数：068 改的是候选集
            // 过滤与点击路由，067 只改这里的列数与 Key。两个计划必须**串行**。
            key: WaterfallOrderKey([for (final item in items) item.id]),
            child: SliverMasonryGrid.count(
                crossAxisCount: readWaterfallColumns(),
                mainAxisSpacing: 12,
                crossAxisSpacing: 8,
                childCount: items.length,
                itemBuilder: (context, index) => PixivLocalDetailCard(
                    item: items[index],
                    tagConfig: config,
                    // 068：走统一路由，不再直接 `_openPixivLocalBlock`
                    // （那一处只留给「作者作品」横排 —— 它按 authorId 精确匹配，
                    // 天然同源）。
                    onTap: () => _openLocalRecommendation(items[index], items),
                    onFavorite: PixivLocalIdentity.fromItem(items[index])
                                ?.workId !=
                            null
                        ? () => _pixivFavorite(item: items[index], manage: true)
                        : null)),
          )),
      if (total > _recommendationPageSize)
        SliverToBoxAdapter(
            child: Center(
                child: TextButton.icon(
                    onPressed: () => _showNextRecommendationPage(total),
                    icon: const Icon(Icons.keyboard_double_arrow_up),
                    label: const Text('下一组推荐')))),
    ];
  }

  Widget _buildPixivLocalDetail(PixivLocalIdentity identity) {
    // 收敛必须在切片之前（068 §5.1 第 6 条）：先按 identity 剔掉越界条目，
    // 后面下面的切片与 `:recommendations.length` 才会自动等于「收敛后的总数」。
    //
    // ⚠️ 这是**替换**上一行 `final recommendations = _buildRecommendations();`，
    // 不是追加：同名追加会直接 `already declared` 编译失败。也**不要**改成新变量名
    // （如 `pixivRecommendations`）而不改下面两处 `recommendations.length` 与
    // 切片 —— 那会让翻页总数仍是未收敛值（「有翻页按钮但点开是空页」）。
    //
    // 顺序是硬要求：一旦先按未收敛结果切片、再在 `_buildPixivLocalRelated` 里
    // 过滤，第 0 页恰好全是越界条目时就会出现「第 0 页空白、翻到下一页才有内容」。
    final recommendations = [
      for (final value in _buildRecommendations())
        if (PixivLocalIdentity.fromItem(value.item) != null) value
    ];
    // 取模切片与漫画分支同构：页码残留时不会得到「总数 > 0 但当前页空」的死页。
    final start = recommendations.isEmpty
        ? 0
        : (_recommendationPage * _recommendationPageSize) %
            recommendations.length;
    final page =
        recommendations.skip(start).take(_recommendationPageSize).toList();
    final history = _historyFor(_comic);
    final info = _buildInfoGroups();
    final folder = PixivDetailSessionScope.favoriteFolderOf(context);
    final folders = pixivLocalFavoriteFolders(_comic);
    final isFavorite =
        folder == null ? folders.isNotEmpty : folders.contains(folder);
    Widget result = CoverMotionPageHost(
      itemScopeKey: Object.hash(
        _comic.id,
        identity.workId,
        Object.hashAll(page.map((item) => item.item.id)),
      ),
      child: PixivDetailShell(
        title: _comic.name,
        author: _recommendationAuthor(_comic),
        images: _pixivImages,
        imagesLoading: _pixivImagesLoading,
        imageError: _pixivImageError,
        onRetryImages: _loadPixivPages,
        actionLabel: '导出',
        actionIcon: Icons.ios_share_outlined,
        actionBusy: _pixivExportBusy,
        onAction: _exportPixiv,
        onActionLongPress: () => _exportPixiv(manifestOnly: true),
        isFavorited: isFavorite,
        favoriteBusy: _pixivFavoriteBusy,
        favoriteLabel: identity.workId == null
            ? '缺少作品 ID，无法本地收藏'
            : isFavorite
                ? '取消本地收藏'
                : '加入本地收藏',
        onFavorite: () => _pixivFavorite(),
        onFavoriteLongPress: () => _pixivFavorite(manage: true),
        onShare: () => _copyText(_comic.name),
        menuItems: [
          const PopupMenuItem(value: 'copy_title', child: Text('复制标题')),
          const PopupMenuItem(value: 'copy_id', child: Text('复制 ID')),
          if (history != null)
            const PopupMenuItem(value: 'continue', child: Text('继续阅读')),
          const PopupMenuItem(value: 'read', child: Text('从头开始')),
          const PopupMenuItem(value: 'pages', child: Text('全部图片')),
          const PopupMenuItem(value: 'manifest', child: Text('导出清单')),
          if (supportsVisitOnline(_comic))
            const PopupMenuItem(value: 'online', child: Text('在线详情')),
          if (_comic case LocalLibraryComicItem(canForgetArchivePassword: true))
            const PopupMenuItem(value: 'forget', child: Text('忘记压缩包密码')),
          if (_canDeleteComic)
            const PopupMenuItem(value: 'delete', child: Text('删除下载')),
        ],
        onMenu: (action) {
          switch (action) {
            case 'copy_title':
              _copyText(_comic.name);
            case 'copy_id':
              _copyText(identity.workId ?? resolveOnlineRawId(_comic));
            case 'continue':
              if (history != null) {
                _onRead(ep: history.ep, page: history.page);
              }
            case 'read':
              if (_pixivPages.isNotEmpty) {
                _onRead(ep: _pixivPages.first.ep, page: 1);
              }
            case 'pages':
              _showPixivPageList();
            case 'manifest':
              _exportPixiv(manifestOnly: true);
            case 'online':
              _onVisitOnline();
            case 'delete':
              _onDelete();
            case 'forget':
              _onForgetArchivePassword();
          }
        },
        sliversBuilder: (context) => [
          SliverToBoxAdapter(
              child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: Wrap(spacing: 12, runSpacing: 8, children: [
                    Text(
                        '${_pixivPages.isEmpty ? '未知' : _pixivPages.length} 张图'),
                    Text(_formatSize(_comic.comicSize)),
                    if (_comic.time != null) Text(_formatTime(_comic.time)),
                  ]))),
          SliverToBoxAdapter(
              child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Wrap(children: [
                    for (final group in info) ...[
                      _infoCard(group.name, title: true),
                      for (final value in group.values)
                        _infoCard(value.displayText,
                            rawSearchValue: group.isTagGroup
                                ? value.effectiveRawValue
                                : null,
                            rawNamespace:
                                group.isTagGroup ? value.rawNamespace : ''),
                    ]
                  ]))),
          ..._buildIntroduction(_getDescription()),
          const PixivDetailFavoriteBoundary(),
          SliverToBoxAdapter(child: _buildPixivLocalAuthor(identity)),
          if (identity.workId != null)
            PixivCommentsSection(
                key: ValueKey('local-comment-${_comic.id}'),
                illustId: identity.workId!,
                autoLoad: false),
          ..._buildPixivLocalRelated(page, recommendations.length),
        ],
      ),
    );
    result = NotificationListener<OverscrollNotification>(
        onNotification: (notification) => _handleRecommendationOverscroll(
            notification, recommendations.length),
        child: result);
    if (_isDeleteOperationRunning) {
      result = Stack(fit: StackFit.expand, children: [
        result,
        Positioned.fill(child: _buildDeleteProgressOverlay()),
      ]);
    }
    return PopScope(canPop: !_isDeleteOperationRunning, child: result);
  }

  void _showPixivPageList() {
    showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (sheetContext) => SafeArea(
                child: SizedBox(
              height: MediaQuery.sizeOf(context).height * .7,
              child: ListView.builder(
                  itemCount: _pixivPages.length,
                  itemBuilder: (_, index) => ListTile(
                      title: Text('第 ${index + 1} 张'),
                      leading: const Icon(Icons.image_outlined),
                      onTap: () {
                        final page = _pixivPages[index];
                        Navigator.pop(sheetContext);
                        _onRead(ep: page.ep, page: page.page);
                      })),
            )));
  }

  /// 启动阶段的标签表是异步预热的。详情页可能先于它完成构建，因此在完成后
  /// 只重建当前页面一次，避免用户必须退出再进入才能看到 EH/NH 中文标签。
  Future<void> _refreshTagTranslationsWhenReady() async {
    if (!shouldTranslateLocalDetailTags(
      localDetailTagDisplaySource(_comic),
      App.locale.languageCode,
    )) {
      return;
    }
    try {
      await loadTagTranslations();
    } catch (_) {
      return;
    }
    await UntranslatedTagCoordinator.instance.flushPending();
    if (mounted) {
      setState(() {});
    }
  }

  /// 下载行自身没有标签时，只读回退到关联收藏条目的标签（89 §14.19）。
  ///
  /// 只在 [LocalLibraryComicItem] 且自身 tags 为空时触发；`_comic` 在异步读取
  /// 期间被替换（刷新 / 远程回填）时用 `identical` 拦住，绝不把旧条目的标签贴
  /// 到新条目上。
  Future<void> _loadFavoriteTagsFallback() async {
    final comic = _comic;
    if (!_localItemNeedsTagFallback(comic)) return;
    final loader =
        widget.debugFavoriteTagsLoader ?? defaultLocalDetailFavoriteTagsLoader;
    List<String> tags;
    try {
      tags = await loader(comic);
    } catch (_) {
      return;
    }
    if (!mounted || !identical(_comic, comic) || tags.isEmpty) return;
    setState(() {
      _favoriteFallbackTags = List<String>.unmodifiable(tags);
      _favoriteFallbackTagsForId = comic.id;
    });
  }

  /// 是否真的需要标签回退：仅本地库条目、且具体记录与包装层都没有非空标签。
  bool _localItemNeedsTagFallback(DownloadedItem comic) {
    if (comic is! LocalLibraryComicItem) return false;
    final concrete = restoreConcreteDownloadedRecord(comic);
    final concreteTags = concrete?.tags ?? const <String>[];
    final ownTags = concreteTags.isNotEmpty ? concreteTags : comic.tags;
    return !ownTags.any((tag) => tag.trim().isNotEmpty);
  }

  Future<void> _resolveCoverIfNeeded() async {
    final comic = _comic;
    if (comic is! LocalLibraryComicItem) {
      return;
    }
    // 路径为空时 `resolveCoverPathForItem` 只会做一次无意义的空路径 stat 并返回
    // null；提前返回，避免测试 / 异常数据触发无谓的 IO 与路径依赖。
    if ((comic.fileSystemPath ?? '').trim().isEmpty) {
      return;
    }
    final path = await LocalLibraryManager().resolveCoverPathForItem(comic);
    if (!mounted || path == null || path.trim().isEmpty) {
      return;
    }
    final normalized = path.trim();
    if (normalized == comic.localCoverPath?.trim()) return;
    setState(() {
      _resolvedCoverPath = normalized;
    });
  }

  @override
  void dispose() {
    _pixivFavoriteChanges?.cancel();
    _scrollController.removeListener(_handleScroll);
    _scrollController.dispose();
    super.dispose();
  }

  void _handleScroll() {
    if (!_scrollController.hasClients) return;
    final showTitle = _scrollController.position.pixels > 136;
    if (showTitle != _showAppbarTitle) {
      setState(() {
        _showAppbarTitle = showTitle;
      });
    }
  }

  Future<void> _loadLocalItems() async {
    // P1-1 注入缝（068）：widget 测试用它构造可控候选池，**不触碰
    // `LocalLibraryManager` 的真实 IO**（sqlite / 路径 / 权限都不在测试里）。
    // 命名与注释对齐 `history_open.dart` 的 `debugResolveDownloadedItem` 先例。
    final injected = widget.debugLocalItems;
    if (injected != null) {
      if (!mounted) return;
      setState(() {
        _localItems
          ..clear()
          ..addAll(injected);
        _invalidateRecommendations();
      });
      return;
    }
    List<DownloadedItem> items;
    final current = _comic;
    if (current is RemoteLibraryComicItem) {
      try {
        final rootId = current.rootId.trim();
        // rootId 为空时取**全部远程条目（跨根）** —— 现状保留（068 P1-2）。
        //
        // 已知边界：远程条目的 scope 按展示标签分桶（服务端 payload 不含
        // `sourceKey`，见 068 §3 F23），因此**跨根同标签会合并**成同一个推荐池。
        // 改它需要服务端先补 `sourceKey` 字段（068 §5.3 P2），本轮不伪造来源。
        items = rootId.isNotEmpty
            ? await _remoteDataSource.fetchItemsForRoot(rootId)
            : await _remoteDataSource.fetchItems();
      } catch (_) {
        items = const <DownloadedItem>[];
      }
    } else {
      items = await LocalLibraryManager().getAll();
    }
    if (!mounted) return;
    setState(() {
      _localItems
        ..clear()
        ..addAll(items);
      _invalidateRecommendations();
    });
  }

  Future<void> _loadRemoteDetailIfNeeded() async {
    final current = _comic;
    if (current is! RemoteLibraryComicItem || current.hasUsableDetailPayload) {
      return;
    }
    try {
      final detail = await current.client.fetchItemDetail(current.id);
      if (!mounted) return;
      setState(() {
        _comic = detail;
      });
    } catch (_) {}
  }

  String get _sourceLabel {
    final label = _comic.sourceDisplayName.trim();
    if (label.isNotEmpty) return label.tl;
    return downloadTypeDisplayName(_comic.type).tl;
  }

  bool get _isAlbum {
    final comic = _comic;
    if (comic is LocalLibraryComicItem) return comic.isAlbum;
    return comic.sourceDisplayName == '图集';
  }

  bool get _canDeleteComic {
    final comic = _comic;
    if (comic is RemoteLibraryRootItem) {
      return false;
    }
    if (comic is RemoteLibraryComicItem) {
      return true;
    }
    if (comic is LocalLibraryComicItem) {
      return comic.fileSystemPath?.trim().isNotEmpty == true;
    }
    return comic.canDelete;
  }

  String _formatSize(double? size) {
    if (size == null) return '未知'.tl;
    if (size > 1024) return '${(size / 1024).toStringAsFixed(1)} GB';
    return '${size.toStringAsFixed(1)} MB';
  }

  String _formatTime(DateTime? time) {
    if (time == null) return '';
    return formatLocalDetailDateTime(time);
  }

  String _recommendationAuthor(DownloadedItem item) {
    final direct = resolveDownloadedAuthors(item).join(', ').trim();
    if (direct.isNotEmpty) {
      return direct;
    }
    try {
      final json = item.toJson();
      for (final key in const ['subtitle', 'subTitle', 'author']) {
        final value = json[key]?.toString().trim();
        if (value != null && value.isNotEmpty) {
          return value;
        }
      }
    } catch (_) {}
    return '';
  }

  List<String> _recommendationTags(DownloadedItem item) {
    if (item.tags.isNotEmpty) {
      return item.tags;
    }
    try {
      final json = item.toJson();
      for (final key in const ['tags', 'tagList', 'metadataTags']) {
        final raw = json[key];
        if (raw is List) {
          final values = raw
              .map((entry) => entry.toString().trim())
              .where((entry) => entry.isNotEmpty)
              .toList(growable: false);
          if (values.isNotEmpty) {
            return values;
          }
        }
      }
    } catch (_) {}
    return const <String>[];
  }

  List<String> _historyTargetsFor(DownloadedItem comic) {
    final reference = localCoverReferenceForItem(comic);
    final localIdentity = reference.startsWith('local_work::')
        ? localCoverIdentityForAlias(reference)
        : null;
    if (localIdentity != null) {
      return [
        reference,
        for (final alias in {
          comic.id,
          if (comic is LocalLibraryComicItem) ...comic.aliases,
        })
          if (localCoverIdentityForAlias(alias) == localIdentity) alias,
      ];
    }
    final targets = <String>{comic.id};
    try {
      final json = comic.toJson();
      for (final key in const [
        'comicId',
        'id',
        'itemId',
        'link',
        'favoriteTarget',
      ]) {
        final value = json[key]?.toString().trim();
        if (value != null && value.isNotEmpty) targets.add(value);
      }
    } catch (_) {}
    if (comic is LocalLibraryComicItem) {
      final originalId = comic.originalId.trim();
      if (originalId.isNotEmpty) targets.add(originalId);
      final favoriteTarget = comic.favoriteTarget?.trim();
      if (favoriteTarget != null && favoriteTarget.isNotEmpty) {
        targets.add(favoriteTarget);
      }
      for (final alias in comic.aliases) {
        final value = alias.trim();
        if (value.isNotEmpty) targets.add(value);
      }
    }
    return targets.toList();
  }

  dynamic _historyFor(DownloadedItem comic) {
    for (final target in _historyTargetsFor(comic)) {
      final history = appdata.history.find(target);
      if (history != null) return history;
    }
    return null;
  }

  Future<void> _onRead({int? ep, int? page}) async {
    final unlocked = await _ensureRemoteArchiveUnlocked();
    if (!unlocked) {
      return;
    }
    await ensureHistoryBeforeRead(
      _comic,
      legacyTargets: _historyTargetsFor(_comic),
    );
    if (!mounted) {
      return;
    }
    await App.openReader(
      () => _comic.createReadingPage(ep: ep, page: page),
      context: context,
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    if (mounted) {
      setState(() {});
    }
  }

  Future<bool> _ensureRemoteArchiveUnlocked() async {
    final comic = _comic;
    if (comic is! RemoteLibraryComicItem || !comic.needsArchivePassword) {
      return true;
    }
    final result = await showArchivePasswordDialog(
      context: context,
      archivePath: comic.remotePath,
      archiveFileName: comic.name,
      format: comic.archiveFormat,
      allowAddToDefaults: false,
      onVerify: (password) => comic.client.unlockArchive(comic.id, password),
    );
    if (result == null) {
      return false;
    }
    comic.archivePasswordMatched = true;
    try {
      final detail = await comic.client.fetchItemDetail(comic.id);
      if (mounted) {
        setState(() {
          _comic = detail.copyWith(archivePasswordMatched: true);
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _comic = comic.copyWith(archivePasswordMatched: true);
        });
      }
    }
    return true;
  }

  Future<void> _onForgetArchivePassword() async {
    final item = _comic;
    if (item is! LocalLibraryComicItem || !item.canForgetArchivePassword) {
      return;
    }
    final confirmed = await confirmForgetArchivePassword(context);
    if (!confirmed ||
        !mounted ||
        !identical(item, _comic) ||
        !item.canForgetArchivePassword) {
      return;
    }
    final path = item.fileSystemPath;
    if (path == null || path.isEmpty) return;
    ArchivePasswordStore.instance.forget(path);
    ArchiveMemoryCache.instance.evictAllForArchive(path);
    item.markArchiveLocked();
    if (mounted) setState(() {});
  }

  Future<void> _onDelete() async {
    if (!_canDeleteComic) {
      _showMessage('当前项目不支持在此删除'.tl);
      return;
    }
    final texts = buildDeleteActionTexts(
      itemName: _comic.name,
      itemLabel: _comic.sourceDisplayName == '图集' ? '图集' : '漫画',
    );
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(texts.title.tl),
        content: Text(texts.content.tl),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text('取消'.tl),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(texts.confirmLabel.tl),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      final error = await _runDeleteOperation();
      if (error != null) {
        _showMessage(error);
        return;
      }
      if (mounted) Navigator.of(context).pop();
    }
  }

  Future<String?> _runDeleteOperation() async {
    if (_isDeleteOperationRunning) {
      return null;
    }
    setState(() {
      _isDeleteOperationRunning = true;
      _deleteProgressCurrent = 1;
      _deleteProgressTotal = 1;
      _deleteProgressActionLabel =
          TrashManager.instance.useTrashByDefault ? '正在放进回收站' : '正在删除';
    });
    App.beginNavigationLock();
    App.temporaryDisablePopGesture = true;
    String? errorText;
    try {
      final comic = _comic;
      if (comic is RemoteLibraryComicItem) {
        await TrashManager.instance.deleteRemoteItems([comic]);
      } else {
        final result = await TrashManager.instance.deleteItem(comic);
        if (!result.ok) {
          errorText = deleteFailureMessage(result.error).tl;
        }
      }
    } catch (e) {
      final message = e is StateError
          ? e.message.toString()
          : e.toString().replaceFirst('Exception: ', '');
      if (message.contains(deleteFailurePermissionDenied) ||
          message.toLowerCase().contains('permission denied')) {
        errorText = deleteFailureMessage(deleteFailurePermissionDenied).tl;
      } else if (message.contains(deleteFailureLocalPathNotFound)) {
        errorText = deleteFailureMessage(deleteFailureLocalPathNotFound).tl;
      } else {
        errorText = message.replaceFirst('Bad state: ', '');
      }
    } finally {
      App.temporaryDisablePopGesture = false;
      App.endNavigationLock();
      if (mounted) {
        setState(() {
          _isDeleteOperationRunning = false;
          _deleteProgressCurrent = 0;
          _deleteProgressTotal = 0;
          _deleteProgressActionLabel = '';
        });
      } else {
        _isDeleteOperationRunning = false;
        _deleteProgressCurrent = 0;
        _deleteProgressTotal = 0;
        _deleteProgressActionLabel = '';
      }
    }
    return errorText;
  }

  Future<void> _onDeleteEpisode(int ep) async {
    if (!_comic.canDelete) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除章节'.tl),
        content: Text('确定要删除"${_comic.eps[ep]}"吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text('取消'.tl),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('删除'.tl),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      final error = await DownloadManager().deleteEpisode(_comic, ep);
      if (error != null) _showMessage(error);
      if (mounted) setState(() {});
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Widget _buildDeleteProgressOverlay() {
    final theme = Theme.of(context);
    final progressText = '$_deleteProgressCurrent/$_deleteProgressTotal';
    final isDesktop = App.isDesktop;
    final barrierColor = Color.alphaBlend(
      theme.colorScheme.primary.withValues(alpha: 0.06),
      Colors.white.withValues(alpha: 0.76),
    );
    final panelColor = Color.alphaBlend(
      theme.colorScheme.primary.withValues(alpha: 0.04),
      theme.colorScheme.surface.withValues(alpha: 0.97),
    );
    return Stack(
      children: [
        ModalBarrier(
          dismissible: false,
          color: barrierColor,
        ),
        Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: isDesktop ? 440 : 300,
              minWidth: isDesktop ? 340 : 260,
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: panelColor,
                borderRadius: BorderRadius.circular(24),
                boxShadow: [
                  BoxShadow(
                    color: theme.colorScheme.shadow.withValues(alpha: 0.08),
                    blurRadius: 24,
                    offset: const Offset(0, 10),
                  ),
                ],
                border: Border.all(
                  color:
                      theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 22,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 36,
                      height: 36,
                      child: CircularProgressIndicator(
                        strokeWidth: 3.2,
                        color: theme.colorScheme.primary,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      isDesktop
                          ? '$_deleteProgressActionLabel $progressText'
                          : _deleteProgressActionLabel,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: theme.colorScheme.onSurface,
                      ),
                    ),
                    if (!isDesktop) ...[
                      const SizedBox(height: 6),
                      Text(
                        progressText,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: theme.colorScheme.primary,
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    Text(
                      '请不要退出，强制退出可能导致操作异常'.tl,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  void _copyText(String text) {
    Clipboard.setData(ClipboardData(text: text));
    _showMessage('已复制'.tl);
  }

  String? _getDescription() {
    try {
      final json = _comic.toJson();
      final candidates = [
        json['description'],
        json['comicItem'] is Map ? json['comicItem']['description'] : null,
        json['intro'],
        json['introduction'],
      ];
      for (final value in candidates) {
        final text = value?.toString().trim();
        if (text != null && text.isNotEmpty) return text;
      }
    } catch (_) {}
    return null;
  }

  String _displayIdFor(DownloadedItem comic) {
    final isAlbum = comic is LocalLibraryComicItem
        ? comic.isAlbum
        : comic.sourceDisplayName == '图集';
    if (isAlbum) {
      return comic.name;
    }
    if (comic is LocalLibraryComicItem) {
      final originalId = comic.originalId.trim();
      if (originalId.isNotEmpty) {
        return originalId;
      }
    }
    final json = comic.toJson();
    for (final key in const ['displayId', 'comicId', 'id', 'itemId']) {
      final value = json[key]?.toString().trim();
      if (value != null && value.isNotEmpty) {
        return value;
      }
    }
    final comicItem = json['comicItem'];
    if (comicItem is Map) {
      for (final key in const ['displayId', 'comicId', 'id']) {
        final value = comicItem[key]?.toString().trim();
        if (value != null && value.isNotEmpty) {
          return value;
        }
      }
    }
    return comic.id;
  }

  // 路径不再在详情信息区显示（按用户要求隐藏），方法保留待恢复。
  // ignore: unused_element
  String? _displayPathForRemoved(DownloadedItem comic) {
    String? fullPath;
    final fileSystemPath = comic.fileSystemPath?.trim();
    if (fileSystemPath != null && fileSystemPath.isNotEmpty) {
      fullPath = fileSystemPath;
    } else {
      final directory = comic.directory?.trim();
      if (directory != null && directory.isNotEmpty) {
        final rootPath =
            (DownloadManager().path ?? appdata.settings[22]).trim();
        fullPath = rootPath.isNotEmpty
            ? '$rootPath${Platform.pathSeparator}$directory'
            : directory;
      }
    }
    if (fullPath == null || fullPath.isEmpty) {
      return null;
    }

    final normalized = fullPath.replaceAll('\\', '/');
    final trimmed = normalized.endsWith('/') && normalized.length > 1
        ? normalized.substring(0, normalized.length - 1)
        : normalized;
    final lastSeparator = trimmed.lastIndexOf('/');
    if (lastSeparator <= 0) {
      return trimmed.replaceAll('/', Platform.pathSeparator);
    }
    return trimmed
        .substring(0, lastSeparator)
        .replaceAll('/', Platform.pathSeparator);
  }

  void _showNextRecommendationPage(int total) {
    if (total <= _recommendationPageSize) return;
    setState(() {
      final pages = (total / _recommendationPageSize).ceil();
      _recommendationPage = (_recommendationPage + 1) % pages;
    });
  }

  List<LocalDetailInfoGroup> _buildInfoGroups() {
    final comic = _comic;
    final groups = <LocalDetailInfoGroup>[];

    void add(
      String key,
      Iterable<String?> values, {
      LocalDetailInfoRole role = LocalDetailInfoRole.normal,
      bool isTagGroup = false,
      bool localizeName = true,
      String rawNamespace = '',
    }) {
      final normalized = values
          .whereType<String>()
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toSet()
          .toList();
      if (normalized.isEmpty) return;
      groups.add(
        LocalDetailInfoGroup(
          name: key,
          role: role,
          isTagGroup: isTagGroup,
          localizeName: localizeName,
          rawNamespace: rawNamespace,
          values: [
            for (final value in normalized)
              LocalDetailInfoValue(displayText: value),
          ],
        ),
      );
    }

    final restored = restoreConcreteDownloadedRecord(comic);
    final concrete =
        restored ?? (comic is LocalLibraryComicItem ? null : comic);
    final resolvedAuthors = concrete == null
        ? (comic is LocalLibraryComicItem
            ? resolveDownloadedAuthorsFromRecord(
                comic.originalId,
                comic.sourceRowJson ?? '',
                fallback: comic,
              )
            : resolveDownloadedAuthors(comic))
        : resolveDownloadedAuthors(concrete);

    void addTagGroup(
      LocalDetailTagDisplayGroup tagGroup,
      LocalDetailInfoRole role,
    ) {
      groups.add(
        LocalDetailInfoGroup(
          name: tagGroup.displayName,
          role: role,
          isTagGroup: true,
          // 无 namespace 时仍是原有通用“标签”标题，交给应用语言包；有
          // namespace 的分类名已由在线权威翻译函数决定，不再二次翻译。
          localizeName: tagGroup.rawNamespace.isEmpty,
          rawNamespace: tagGroup.rawNamespace,
          values: [
            for (final value in tagGroup.values)
              LocalDetailInfoValue(
                displayText: value.displayText,
                // Keep namespace and value separate. Recombining a complete
                // `namespace:value` string with rawNamespace would produce
                // `artist:artist:value` for EH/NH local searches.
                rawValue: value.rawValue,
                rawNamespace: value.rawNamespace,
              ),
          ],
        ),
      );
    }

    void addMergedTagGroups(
      List<LocalDetailTagDisplayGroup> tagGroups,
      LocalDetailInfoRole role,
    ) {
      if (tagGroups.isEmpty) return;
      final values = <LocalDetailInfoValue>[];
      final seen = <String>{};
      for (final tagGroup in tagGroups) {
        for (final value in tagGroup.values) {
          final identity = '${value.rawNamespace}\u0000${value.rawText}';
          if (!seen.add(identity)) continue;
          values.add(LocalDetailInfoValue(
            displayText: value.displayText,
            rawValue: value.rawValue,
            rawNamespace: value.rawNamespace,
          ));
        }
      }
      if (values.isEmpty) return;
      final firstGroup = tagGroups.first;
      groups.add(LocalDetailInfoGroup(
        name: firstGroup.displayName,
        role: role,
        isTagGroup: true,
        localizeName: firstGroup.rawNamespace.isEmpty,
        rawNamespace: firstGroup.rawNamespace,
        values: values,
      ));
    }

    add('ID', [_displayIdFor(comic)], role: LocalDetailInfoRole.id);
    if (comic.type == DownloadType.jm || comic.type == DownloadType.picacg) {
      add('作者', [resolvedAuthors.join(', ')],
          role: LocalDetailInfoRole.creator);
    }
    add(
      localDetailDownloadTimeLabel,
      [_formatTime(comic.time)],
      role: LocalDetailInfoRole.downloadTime,
    );
    // 上传者：EH 有 `DownloadedGallery.uploader`；JS 源下载记录存
    // `CustomDownloadedItem.uploader`（120 号计划）。**必须**同时判
    // `isJsSourceKey`：`CustomDownloadedItem` 也被声明式 / Komiic / Pixiv 使用
    // （type 恒 other），不加判据会让这些源也冒出「上传者」行（超出本轮范围）。
    final isJsDownload =
        concrete is CustomDownloadedItem && isJsSourceKey(concrete.sourceKey);
    final String uploader;
    if (concrete is DownloadedGallery) {
      uploader = concrete.uploader;
    } else if (isJsDownload) {
      uploader = concrete.uploader;
    } else {
      uploader = '';
    }
    if (comic.type == DownloadType.ehentai || isJsDownload) {
      add('上传者', [uploader], role: LocalDetailInfoRole.uploader);
    }

    if (comic is LocalLibraryComicItem && comic.isArchiveItem) {
      add('格式', [comic.archiveFormatDisplay]);
      final path = comic.fileSystemPath;
      if (path != null && path.isNotEmpty) {
        try {
          final bytes = File(path).statSync().size;
          final mb = bytes / (1024 * 1024);
          add('文件大小', ['${mb.toStringAsFixed(1)} MB']);
        } catch (_) {}
      }
      final chapterCount = comic.eps.length;
      if (chapterCount > 0) {
        add('章节数', ['$chapterCount']);
      }
    }

    final concreteTags = concrete?.tags ?? const <String>[];
    final ownTags = concreteTags.isNotEmpty ? concreteTags : comic.tags;
    final favoriteFallbackTags = _favoriteFallbackTagsForId == comic.id
        ? _favoriteFallbackTags
        : const <String>[];
    // 自身有标签就优先用自身的；全都为空时才用关联收藏条目的只读回退。
    final flatTags = ownTags.any((tag) => tag.trim().isNotEmpty)
        ? ownTags
        : favoriteFallbackTags;
    final categorizedTags = concrete is NhentaiDownloadedComic
        ? concrete.categorizedTags
        : const <String, List<String>>{};
    final tagGroups = buildLocalDetailTagDisplayGroups(
      // venera 写回的内置 EH/NH 条目 type 恒为 other；按锚点还原来源类型，
      // 让回退来的标签也能按分类分组并参与翻译（89 §14.19）。
      source: localDetailTagDisplaySource(comic),
      flatTags: flatTags,
      categorizedTags: categorizedTags,
      languageCode: App.locale.languageCode,
    );
    final languageTagGroups = <LocalDetailTagDisplayGroup>[];
    final sourceTimeTagValues = <String>[];
    final nhSourcePageValues = <String>[];
    for (final tagGroup in tagGroups) {
      final role = localDetailInfoRoleForNamespace(tagGroup.rawNamespace);
      switch (role) {
        case LocalDetailInfoRole.creator:
          addTagGroup(tagGroup, role);
          break;
        case LocalDetailInfoRole.language:
          languageTagGroups.add(tagGroup);
          break;
        case LocalDetailInfoRole.sourceTime:
          sourceTimeTagValues.addAll(
            tagGroup.values.map((value) => value.rawValue),
          );
          break;
        case LocalDetailInfoRole.pageCount:
          nhSourcePageValues.addAll(
            tagGroup.values.map((value) => value.rawValue),
          );
          break;
        default:
          addTagGroup(tagGroup, role);
          break;
      }
    }
    _appendConcreteInfoGroups(concrete, (key, values) => add(key, values));

    final episodeFiles = comic is LocalLibraryComicItem
        ? comic.episodeFiles
        : const <int, Iterable<String>>{};
    final pageCount = resolveLocalDetailPageCount(
      source: comic.type,
      episodeFiles: episodeFiles,
      ehFallbackPageCount:
          concrete is DownloadedGallery ? concrete.pageCount : null,
      nhSourcePageValues: nhSourcePageValues,
    );
    if (pageCount != null) {
      add('页数', ['$pageCount'], role: LocalDetailInfoRole.pageCount);
    }
    addMergedTagGroups(languageTagGroups, LocalDetailInfoRole.language);

    final concreteSourceTime = concrete is DownloadedGallery
        ? concrete.sourceTime
        : concrete is DownloadedComic
            ? concrete.sourceTime
            : '';
    final sourceTimeValues = concreteSourceTime.trim().isNotEmpty
        ? <String>[concreteSourceTime]
        : sourceTimeTagValues;
    add(
      '时间',
      sourceTimeValues.map(formatLocalDetailSourceTime),
      role: LocalDetailInfoRole.sourceTime,
    );
    return orderLocalDetailInfoGroups(groups);
  }

  // 07号计划：还原具体子类实例后追加 JM/Picacg 的来源元数据分组。NH 分类桶
  // 已在来源感知标签显示模型中统一处理，以免和 flat 标签重复。
  void _appendConcreteInfoGroups(
    DownloadedItem? concrete,
    void Function(String key, Iterable<String?> values) add,
  ) {
    if (concrete == null) {
      return;
    }
    if (concrete is DownloadedJmComic) {
      add('作品', concrete.works);
      add('演员', concrete.actors);
    } else if (concrete is DownloadedComic) {
      add('汉化组', [concrete.chineseTeam]);
      add('分类', concrete.categories);
    }
  }

  List<_LocalRecommendation> _buildRecommendations() {
    final mode = normalizeLocalDetailRecommendationMode(
      appdata.settings[localDetailRecommendationSettingIndex],
    );
    // 顺序硬要求（068 P1-3 的护栏）：**先算 scope、再判缓存命中**。
    // 反过来（先判命中、命中就 return）会让「命中缓存的那一帧」没有往
    // `_scopeCache` 落当前项，P1-3 的 assert 会误报。
    final scope = _scopeOf(_comic);
    // 命中缓存：_comic 实例、推荐模式与来源 scope 都未变、且未被显式失效
    // （走 `_invalidateRecommendations()`）时直接复用。
    if (_recommendationsCache != null &&
        identical(_recCacheComic, _comic) &&
        _recCacheMode == mode &&
        _recCacheScope == scope.toString()) {
      return _recommendationsCache!;
    }
    final result = _computeRecommendations(mode, scope);
    _recommendationsCache = result;
    _recCacheComic = _comic;
    _recCacheMode = mode;
    _recCacheScope = scope.toString();
    assert(() {
      // 缓存非空 ⇒ 当前条目一定在 scope 缓存里（mode=='5' 也一样，因为
      // `_buildRecommendations` 先算 scope 再判命中/写缓存）。只防「有人清了
      // 一个忘了另一个」。
      //
      // 判据是 **containsKey(_scopeKeyOf(_comic))**，**不是** `_scopeCache.isEmpty`：
      // 后者在「池里恰好只有当前项」或「命中缓存那一帧没算 scope」时会误报，
      // 且 `mode == '5'` 的空列表缓存也会被误伤。
      //
      // 前提是本方法开头「先算 scope、再判命中」的顺序被严格执行；若改成
      // 「先判命中、命中就 return」，这条会立刻炸 —— 这是**故意**的护栏。
      if (_recommendationsCache != null &&
          !_scopeCache.containsKey(_scopeKeyOf(_comic))) {
        throw StateError(
            'recommendation cache alive but scope cache lost ${_scopeKeyOf(_comic)}');
      }
      return true;
    }());
    return result;
  }

  /// 推荐相关的**唯一失效入口**（068）：结果缓存 + scope 记忆 + 翻页游标。
  ///
  /// 只清 `_recommendationsCache` 是不够的：`_scopeCache` 与实际条目列表必须
  /// 同生共死，漏清会表现为「删了还在推荐里」。将来任何「条目来源被改写」的
  /// 路径也必须走这里，不许各自 `= null`。
  void _invalidateRecommendations() {
    _recommendationsCache = null;
    _recCacheComic = null;
    _recCacheMode = null;
    _recCacheScope = null;
    _scopeCache.clear();
    _recommendationPage = 0;
  }

  /// `_scopeOf` 的缓存键（068）。
  ///
  /// 为什么要加 `runtimeType` 前缀：本地库条目的 `id` 是
  /// `local_download::<source>::<rawId>` 复合 id，全局唯一，单用 `id` 也够；
  /// **但远程条目的 `id` 就是 `remoteId`**，不同 root 下可能撞值，且两者
  /// kind / 标签可能不同。统一加类型前缀，**不要**「简化」回 `item.id`
  /// —— 那会变成「跨根同 remoteId 互相污染 scope」，静默且极难复现。
  String _scopeKeyOf(DownloadedItem item) => '${item.runtimeType}|${item.id}';

  /// 带记忆的来源 scope 归类（068）。纯逻辑在
  /// `foundation/local_detail_recommendation.dart`，这里只负责缓存。
  LocalDetailRecommendationScope _scopeOf(DownloadedItem item) =>
      _scopeCache.putIfAbsent(
        _scopeKeyOf(item),
        () => localDetailRecommendationScopeOf(item),
      );

  List<_LocalRecommendation> _computeRecommendations(
    String mode,
    LocalDetailRecommendationScope currentScope,
  ) {
    // 注意：scope 是**入参**，在 `_buildRecommendations()` 里已经算过
    // （不是「提前返回在取 scope 之前」）。`mode == '5'` 时仍然会走
    // `_scopeOf(_comic)` 并把空列表与 scope 一起写进缓存——这是**故意**的：
    // 反过来的话 `_scopeCache` 会缺当前项，P1-3 断言与 A6 自查同时失真。
    if (mode == '5') return const [];

    final current = _comic;
    final currentName = current.name;
    final currentAuthor = _recommendationAuthor(current).trim().toLowerCase();
    final currentTags = _recommendationTags(current)
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toSet();
    final currentTopics = _nameTopics(currentName);
    final albumOnly = _isAlbum;

    final recommendations = <_LocalRecommendation>[];
    for (final item in _localItems) {
      // 自排除（与改动前逐字等价，三项判据见
      // `isSameLocalDetailRecommendationItem`）。
      if (isSameLocalDetailRecommendationItem(current, item)) continue;
      // 新增：同源 + 同形态。**必须在打分之前** continue —— 跨源候选一旦进入
      // 打分就会按名称/作者/标签相似度混进列表，那正是本次要消掉的症状。
      if (!_scopeOf(item).matches(currentScope)) continue;

      final nameScore = _nameSimilarity(currentName, item.name);
      final itemAuthor = _recommendationAuthor(item).trim().toLowerCase();
      final sameAuthor =
          currentAuthor.isNotEmpty && currentAuthor == itemAuthor;
      final itemTags = _recommendationTags(item)
          .map((e) => e.trim().toLowerCase())
          .where((e) => e.isNotEmpty)
          .toSet();
      final tagMatches = currentTags.intersection(itemTags).length;
      final topicMatches =
          currentTopics.intersection(_nameTopics(item.name)).length;
      final hasTopic = topicMatches > 0 || nameScore >= 0.36;

      double score;
      String reason;
      if (albumOnly) {
        score = nameScore * 1000;
        reason = '名称相似'.tl;
        if (score <= 0) continue;
      } else {
        final strongName = nameScore >= 0.62;
        final authorAndTopic = sameAuthor && hasTopic;
        final sameTopic = hasTopic;
        final hasTags = tagMatches > 0;

        switch (mode) {
          case '1':
            if (nameScore <= 0) continue;
            score = nameScore * 1000 + tagMatches * 20 + (sameAuthor ? 80 : 0);
            reason = '名称相似'.tl;
            break;
          case '2':
            if (!authorAndTopic) continue;
            score =
                3000 + topicMatches * 80 + nameScore * 300 + tagMatches * 20;
            reason = '同作者 + 同题材'.tl;
            break;
          case '3':
            if (!sameTopic) continue;
            score = 2000 + topicMatches * 90 + nameScore * 400;
            reason = '同题材'.tl;
            break;
          case '4':
            if (!hasTags) continue;
            score = 1000 +
                tagMatches * 120 +
                nameScore * 200 +
                (sameAuthor ? 60 : 0);
            reason = '同标签'.tl;
            break;
          case '0':
          default:
            if (strongName) {
              score = 4000 + nameScore * 1000 + tagMatches * 20;
              reason = '名称高度相似'.tl;
            } else if (authorAndTopic) {
              score =
                  3000 + topicMatches * 100 + nameScore * 400 + tagMatches * 20;
              reason = '同作者 + 同题材'.tl;
            } else if (sameTopic) {
              score = 2000 + topicMatches * 100 + nameScore * 400;
              reason = '同题材'.tl;
            } else if (hasTags) {
              score = 1000 + tagMatches * 120 + nameScore * 200;
              reason = '同标签'.tl;
            } else {
              continue;
            }
            break;
        }
      }

      recommendations
          .add(_LocalRecommendation(item: item, score: score, reason: reason));
    }

    recommendations.sort((a, b) {
      final score = b.score.compareTo(a.score);
      if (score != 0) return score;
      final at = a.item.time ?? DateTime.fromMillisecondsSinceEpoch(0);
      final bt = b.item.time ?? DateTime.fromMillisecondsSinceEpoch(0);
      return bt.compareTo(at);
    });
    // 一次性计数日志（068 P1-4，只记一行）：真机核对「到底过滤掉了多少」。
    // 逐条打印会让日志在千条池子上爆炸，所以只留计数。
    LogManager.addLog(
      LogLevel.info,
      'LocalRecommendation',
      'scope=${currentScope.toString()} pool=${_localItems.length} '
          'selected=${recommendations.length} mode=$mode',
    );
    return recommendations;
  }

  Set<String> _nameTopics(String value) {
    final normalized = value
        .toLowerCase()
        .replaceAll(RegExp(r'[\[\]【】()（）「」『』<>《》!！?？:：,，.。_\-]+'), ' ');
    final matches = RegExp(r'[a-z0-9]{3,}|[\u4e00-\u9fa5]{2,}|[ぁ-んァ-ンー]{2,}')
        .allMatches(normalized)
        .map((e) => e.group(0)!)
        .where((e) => e.length >= 2)
        .toSet();
    return matches;
  }

  double _nameSimilarity(String a, String b) {
    final left = _normalizeName(a);
    final right = _normalizeName(b);
    if (left.isEmpty || right.isEmpty) return 0;
    if (left == right) return 1;
    if (left.contains(right) || right.contains(left)) {
      final minLen = math.min(left.length, right.length);
      final maxLen = math.max(left.length, right.length);
      return 0.72 + (minLen / maxLen) * 0.18;
    }
    final leftBigrams = _bigrams(left);
    final rightBigrams = _bigrams(right);
    if (leftBigrams.isEmpty || rightBigrams.isEmpty) return 0;
    final intersection = leftBigrams.intersection(rightBigrams).length;
    return (2 * intersection) / (leftBigrams.length + rightBigrams.length);
  }

  String _normalizeName(String value) {
    return value
        .toLowerCase()
        .replaceAll(RegExp(r'\[[^\]]*\]|【[^】]*】|\([^)]*\)|（[^）]*）'), '')
        .replaceAll(RegExp(r'[^a-z0-9\u4e00-\u9fa5ぁ-んァ-ンー]+'), '');
  }

  Set<String> _bigrams(String value) {
    if (value.length < 2) return {value};
    return {
      for (int i = 0; i < value.length - 1; i++) value.substring(i, i + 2),
    };
  }

  bool _handleRecommendationOverscroll(
      OverscrollNotification notification, int total) {
    if (notification.metrics.axis != Axis.vertical ||
        notification.dragDetails == null ||
        notification.overscroll <= 0 ||
        total <= _recommendationPageSize) {
      return false;
    }
    final metrics = notification.metrics;
    if (metrics.pixels < metrics.maxScrollExtent - 24) return false;
    _bottomPullDistance += notification.overscroll;
    if (_bottomPullDistance >= 120) {
      _showNextRecommendationPage(total);
      _bottomPullDistance = 0;
    }
    return false;
  }

  Future<void> _showRecommendationSettings() async {
    var mode = normalizeLocalDetailRecommendationMode(
      appdata.settings[localDetailRecommendationSettingIndex],
    );
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return Dialog(
              insetPadding:
                  const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(18)),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 12, 12, 8),
                        child: Row(
                          children: [
                            Text(
                              '相关推荐设置'.tl,
                              style: const TextStyle(
                                  fontSize: 18, fontWeight: FontWeight.w600),
                            ),
                            const Spacer(),
                            IconButton(
                              icon: const Icon(Icons.close),
                              onPressed: () => Navigator.pop(dialogContext),
                            ),
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                        child: Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: Text(
                            '推荐范围：仅同一来源与同一形态'.tl,
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                      ),
                      for (final entry in const <MapEntry<String, String>>[
                        MapEntry('0', '智能推荐'),
                        MapEntry('1', '名称相似优先'),
                        MapEntry('2', '同作者 + 同题材'),
                        MapEntry('3', '同题材'),
                        MapEntry('4', '同标签最多'),
                        MapEntry('5', '不推荐'),
                      ])
                        ListTile(
                          leading: Icon(
                            mode == entry.key
                                ? Icons.radio_button_checked
                                : Icons.radio_button_unchecked,
                          ),
                          title: Text(entry.value.tl),
                          onTap: () async {
                            setDialogState(() => mode = entry.key);
                            appdata.settings[
                                    localDetailRecommendationSettingIndex] =
                                entry.key;
                            await appdata.updateSettings();
                            if (mounted) {
                              setState(() => _recommendationPage = 0);
                            }
                          },
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildCover(BuildContext context, double width, double height) {
    final legacyTargets = <String>{
      ..._historyTargetsFor(_comic),
      if (_comic is RemoteLibraryComicItem)
        ...(_comic as RemoteLibraryComicItem).candidateValues,
    };
    final remoteProvider = _comic is RemoteLibraryComicItem
        ? (_comic as RemoteLibraryComicItem).coverImageProvider
        : _comic is RemoteLibraryRootItem
            ? (_comic as RemoteLibraryRootItem).coverImageProvider
            : null;
    final heroTag = 'local-cover-${_comic.id}';
    return WorkCoverBuilder(
      identity: (
        _comic.id,
        _comic.localCoverPath,
        _resolvedCoverPath,
        width,
        height,
      ),
      resolve: () {
        if (remoteProvider != null) return Future.value(remoteProvider);
        final fallback = _resolvedCoverPath?.trim().isNotEmpty == true
            ? _resolvedCoverPath!.trim()
            : (_comic.localCoverPath?.trim() ?? '');
        return resolveWorkCover(
          candidates: [_comic.id, ...legacyTargets],
          exactLocalId: _comic.id,
          fallbackCover: fallback,
          // 详情页的本地封面不主动转为网络请求；本地失败仍显示原占位。
          headersBuilder: (_) => null,
        );
      },
      builder: (context, coverProvider) => GestureDetector(
        onTap: coverProvider != null
            ? () => _showCoverPreviewProvider(coverProvider)
            : null,
        child: Container(
          width: width,
          height: height,
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.primaryContainer,
            borderRadius: BorderRadius.circular(12),
          ),
          clipBehavior: Clip.antiAlias,
          child: coverProvider != null
              ? Hero(
                  tag: heroTag,
                  child: Image(
                    image: coverProvider,
                    fit: BoxFit.cover,
                    filterQuality: FilterQuality.medium,
                    isAntiAlias: true,
                    errorBuilder: (_, __, ___) => _placeholderCover(),
                  ),
                )
              : _placeholderCover(),
        ),
      ),
    );
  }

  Widget _placeholderCover() {
    return const Center(child: Icon(Icons.image_not_supported, size: 36));
  }

  void _showCoverPreviewProvider(ImageProvider<Object> coverProvider) {
    App.globalTo(
      () => _CoverPreviewPage(
        imageProvider: coverProvider,
        heroTag: 'local-cover-${_comic.id}',
      ),
    );
  }

  Widget _sectionHeader(String title, {Widget? trailing}) {
    return SliverToBoxAdapter(
      child: Column(
        children: [
          const Divider(),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: Row(
              children: [
                Text(
                  title.tl,
                  style: const TextStyle(
                      fontWeight: FontWeight.w500, fontSize: 18),
                ),
                const Spacer(),
                if (trailing != null) trailing,
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _openRecommendationSearch(String keyword) {
    final normalized = keyword.trim();
    if (normalized.isEmpty) {
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => LocalSearchPage(initialKeyword: normalized),
      ),
    );
  }

  String _localInfoSearchKeyword({
    required String displayText,
    String? rawSearchValue,
    String rawNamespace = '',
  }) {
    // appdata.localTagClickMode: 'raw' = 英文原文；其余（含默认 'zh'）= 中文译文。
    final prefersRaw = appdata.localTagClickMode == 'raw';
    return buildLocalInfoSearchKeyword(
      displayText: displayText,
      rawValue: rawSearchValue,
      rawNamespace: rawNamespace,
      preferTranslated: !prefersRaw,
    );
  }

  bool _isPlaceholderInfoValue(String value) {
    final normalized = value.trim();
    return normalized.isEmpty || normalized == '未知'.tl;
  }

  Widget _infoCard(
    String text, {
    bool title = false,
    String? rawSearchValue,
    String rawNamespace = '',
  }) {
    final isPlaceholder = _isPlaceholderInfoValue(text);
    final displayText = text.trim().isEmpty ? '未知'.tl : text;
    final colorScheme = Theme.of(context).colorScheme;
    final card = Card(
      margin: EdgeInsets.zero,
      color: title
          ? colorScheme.primaryContainer.withAlpha(160)
          : ElevationOverlay.applySurfaceTint(
              colorScheme.surface,
              colorScheme.surfaceTint,
              3,
            ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
      ),
      elevation: 0,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
        child: Text(displayText, style: const TextStyle(fontSize: 13)),
      ),
    );
    if (title || isPlaceholder) {
      return Container(
        margin: const EdgeInsets.fromLTRB(4, 4, 4, 4),
        child: card,
      );
    }
    final keyword = _localInfoSearchKeyword(
      displayText: displayText,
      rawSearchValue: rawSearchValue,
      rawNamespace: rawNamespace,
    );
    return Container(
      margin: const EdgeInsets.fromLTRB(4, 4, 4, 4),
      child: InfoValueAction(
        data: InfoValueData(
          displayText: displayText,
          rawSearchValue: rawSearchValue ?? displayText,
          rawNamespace: rawNamespace,
        ),
        onSearch:
            keyword.isEmpty ? null : () => _openRecommendationSearch(keyword),
        child: card,
      ),
    );
  }

  Future<void> _onVisitOnline() async {
    if (_isCheckingOnline) return;
    final comic = _comic;
    // 走候选链（89 §14.19）：内置源不可用（R18 隐藏 / 停用 / 无实现）时按设置
    // 优先度尝试同站点 JS/自定源；不再出现「venera 写回的 NH 条目直接打内置
    // NH → 403 / 站点验证页」。全部不可用时合并原因提示，绝不静默失败。
    //
    // 124 §124.12：候选链只按设置判断，内置 NH 启用 + R18 可见时仍首选内置；
    // 用户 2026-12-26 真机：内置 NH 未登录 → CF 403 challenge，而 JS 源
    // nhentai 已登录 API 200。所以首选内置 NH 且同站 JS 源可用时先探测内置
    // 详情接口；失败才改开 JS 并提示，内置可用仍走内置。
    _isCheckingOnline = true;
    if (mounted) setState(() {});
    LocalDetailOnlineOpenResult result;
    try {
      result = await resolveLocalDetailOnlineOpenWithCheck(
        comic,
        detailFetcher: widget.debugOnlineComicDetailFetcher,
      );
    } catch (e, s) {
      LogManager.addLog(
        LogLevel.error,
        'LocalComicDetailPage',
        '_onVisitOnline: check failed type=${comic.type} id="${comic.id}": $e\n$s',
      );
      if (mounted) _showMessage('在线详情打开失败，请稍后重试'.tl);
      return;
    } finally {
      _isCheckingOnline = false;
      if (mounted) setState(() {});
    }
    if (!mounted) return;
    final page = result.page;
    if (page == null) {
      final reason = result.unavailableReason ?? '该本地记录缺少有效的在线ID，无法查看在线详情';
      LogManager.addLog(
        LogLevel.warning,
        'LocalComicDetailPage',
        '_onVisitOnline: no online page for type=${comic.type} '
            'id="${comic.id}" reason=$reason',
      );
      _showMessage(reason.tl);
      return;
    }
    // 降级成功仍要提示（如 R18 开关未打开、已改用 JS 源）：先在本页
    // ScaffoldMessenger 上提示，再 push；SnackBar 会随新路由继续显示。
    final notice = result.notice;
    if (notice != null) _showMessage(notice);
    App.pushInner(() => page);
  }

  /// 右上角「更新信息」菜单项的入口（07 号计划；89 §15 T8 扩到 JS 源）。
  ///
  /// 可见性由 `supportsLocalItemUpdateInfo(comic)` 决定（`_showTitleActionsMenu`）：
  /// - 旧四源（jm / picacg / nhentai / ehentai）原生下载行走各自的原生网络分支
  ///   （校验前置逻辑：先用 06号计划的 resolveOnlineRawId/extractJmNumericId/
  ///   extractNhentaiNumericId 校验，失败直接提示中断，不发起网络请求）；
  /// - 其它可识别来源（T2 归一后的 JS 源 / venera 写回的内置源行 /
  ///   Pixiv / Komiic 等 [CustomDownloadedItem]）走统一详情
  ///   [fetchOnlineComicDetail]（`resolveLocalDetailUpdateInfoPlan` 归一
  ///   sourceKey + target）；源未装 / 已停用 / 缺在线 id 在发请求前就给出
  ///   可读原因（`LocalDetailUpdateInfoPlan.errorMessage`）。
  ///
  /// 契约：网络拉取必须完全成功之后才触发写库；任一环节失败（网络异常 /
  /// 写回失败）都不改动 `_comic` 内存状态与磁盘数据，不做部分覆盖的中间状态。
  /// 写回走 `_applyUpdateInfoOverwrite` → `buildUpdatedDownloadedRecord`
  /// （统一详情 → [buildUpdatedCustomDownloadedRecord]：name / subTitle / tags /
  /// cover / uploader / pageCount；结构身份字段保留）。
  Future<void> _onUpdateInfo() async {
    if (_isUpdatingInfo) {
      return;
    }
    final comic = _comic;
    if (comic is! LocalLibraryComicItem) {
      _showMessage('该本地记录未关联本地数据库，无法更新信息'.tl);
      return;
    }
    final rawId = resolveOnlineRawId(comic);

    Future<UpdateInfoFetchResult?> fetchOverlay(
      Future<UpdateInfoFetchResult?> Function() body,
    ) async {
      setState(() => _isUpdatingInfo = true);
      try {
        return await body();
      } finally {
        if (mounted) setState(() => _isUpdatingInfo = false);
      }
    }

    UpdateInfoFetchResult? fetchResult;
    if (comic.type == DownloadType.jm) {
      final numericId = extractJmNumericId(rawId);
      if (numericId == null) {
        _showMessage('该本地记录缺少有效的在线ID，无法更新信息'.tl);
        return;
      }
      fetchResult = await fetchOverlay(() async {
        final res = await JmNetwork().getComicInfo(numericId);
        if (res.error) {
          return UpdateInfoFetchResult.failure(res.errorMessageWithoutNull);
        }
        return UpdateInfoFetchResult.jm(res.data);
      });
    } else if (comic.type == DownloadType.picacg) {
      if (rawId.isEmpty) {
        _showMessage('该本地记录缺少有效的在线ID，无法更新信息'.tl);
        return;
      }
      fetchResult = await fetchOverlay(() async {
        final res = await PicacgNetwork().getComicInfo(rawId);
        if (res.error) {
          return UpdateInfoFetchResult.failure(res.errorMessageWithoutNull);
        }
        return UpdateInfoFetchResult.picacg(res.data);
      });
    } else if (comic.type == DownloadType.nhentai) {
      final numericId = extractNhentaiNumericId(rawId);
      if (numericId == null) {
        _showMessage('该本地记录缺少有效的在线ID，无法更新信息'.tl);
        return;
      }
      fetchResult = await fetchOverlay(() async {
        final res = await NhentaiNetwork().getComicInfo(numericId);
        if (res.error) {
          return UpdateInfoFetchResult.failure(res.errorMessageWithoutNull);
        }
        return UpdateInfoFetchResult.nhentai(res.data);
      });
    } else if (comic.type == DownloadType.ehentai) {
      final link = resolveEhGalleryLink(comic);
      if (link == null) {
        _showMessage('该本地记录缺少有效的在线链接，无法更新信息'.tl);
        return;
      }
      fetchResult = await fetchOverlay(() async {
        final res = await getEhGalleryInfoWithContentWarning(
          context: context,
          link: link,
        );
        if (res.error) {
          return UpdateInfoFetchResult.failure(
            isEhContentWarning(res) ? '已取消内容警告确认' : res.errorMessageWithoutNull,
          );
        }
        return UpdateInfoFetchResult.ehentai(res.data);
      });
    } else {
      // 89 §15 T8：T2 归一后的 JS 源行 / venera 写回的内置源行（CustomDownloadedItem，
      // type 恒 other）走统一详情 [fetchOnlineComicDetail]：一次拿全 DTO，再写回
      // download 行 json 的元数据字段（name/subTitle/tags/cover/uploader/pageCount）。
      // 旧四源（jm/picacg/nhentai/ehentai）仍走上面对应的原生分支。
      final plan = resolveLocalDetailUpdateInfoPlan(comic);
      if (!plan.supported) {
        // 菜单可见性已排除不支持的来源，这里同样是防御性兜底。
        return;
      }
      if (!plan.isReady) {
        _showMessage(
          (plan.errorMessage ?? '该本地记录缺少有效的在线ID，无法更新信息').tl,
        );
        return;
      }
      fetchResult = await fetchOverlay(() async {
        final fetched = await fetchOnlineComicDetail(
          sourceKey: plan.sourceKey!,
          target: plan.target!,
          detailFetcher: widget.debugOnlineComicDetailFetcher,
          // 用户主动点「更新信息」→ 强制重新取数（绕过 TTL 缓存；成功后仍写缓存）。
          useCache: false,
        );
        final detail = fetched.detail;
        if (!fetched.isSuccess || detail == null) {
          return UpdateInfoFetchResult.failure(
            fetched.errorMessage ??
                fetched.failureKind?.defaultMessage ??
                '作品详情获取失败',
          );
        }
        return UpdateInfoFetchResult.online(detail);
      });
    }

    if (!mounted || fetchResult == null) {
      return;
    }
    if (fetchResult.errorMessage != null) {
      _showMessage('更新信息失败：${fetchResult.errorMessage}'.tl);
      return;
    }

    final ok = await _applyUpdateInfoOverwrite(comic, fetchResult);
    if (!mounted) return;
    if (ok) {
      _showMessage('信息已更新'.tl);
    } else {
      _showMessage('更新信息失败：写回本地数据库失败'.tl);
    }
  }

  /// 网络拉取已完全成功后才调用：把新拉取的元数据整体覆盖进具体子类实例，
  /// 序列化写回 sourceDbPath 对应行的 json/title/subtitle 列，成功后刷新
  /// `_comic` 内存状态。任一步失败都直接返回 false，不做半成品覆盖
  /// （旧实例保持不变，_comic 与磁盘数据不会产生不一致）。
  Future<bool> _applyUpdateInfoOverwrite(
    LocalLibraryComicItem comic,
    UpdateInfoFetchResult fetchResult,
  ) async {
    final sourceDbPath = comic.sourceDbPath?.trim();
    final sourceDbId = comic.sourceDbId?.trim();
    if (sourceDbPath == null ||
        sourceDbPath.isEmpty ||
        sourceDbId == null ||
        sourceDbId.isEmpty) {
      return false;
    }
    final rawJson = comic.sourceRowJson;
    if (rawJson == null || rawJson.trim().isEmpty) {
      return false;
    }
    final existing = restoreConcreteDownloadedRecord(comic);
    if (existing == null) {
      return false;
    }

    final updated = buildUpdatedDownloadedRecord(existing, fetchResult);
    if (updated == null) {
      return false;
    }

    String newJson;
    try {
      newJson = jsonEncode(updated.toJson());
    } catch (_) {
      return false;
    }

    bool wrote;
    try {
      final debugWriter = widget.debugUpdateSourceDbRowMetadata;
      wrote = await (debugWriter != null
          ? debugWriter(
              sourceDbPath: sourceDbPath,
              sourceDbId: sourceDbId,
              newTitle: updated.name,
              newSubtitle: updated.subTitle,
              newJson: newJson,
            )
          : TrashManager.instance.updateSourceDbRowMetadata(
              sourceDbPath: sourceDbPath,
              sourceDbId: sourceDbId,
              newTitle: updated.name,
              newSubtitle: updated.subTitle,
              newJson: newJson,
            ));
    } catch (e) {
      LogManager.addLog(
        LogLevel.error,
        'LocalComicDetailPage',
        '_applyUpdateInfoOverwrite: write failed: $e',
      );
      return false;
    }
    if (!wrote) {
      return false;
    }

    // 写回成功后刷新页面状态：复用页面初始化时加载 _comic 的同一套逻辑，重新读取
    // 该行数据，让"信息"区立即显示新值，不需要用户手动退出再重进页面。
    final refreshed = LocalLibraryComicItem(
      itemId: comic.itemId,
      originalId: comic.originalId,
      type: comic.type,
      name: updated.name,
      subTitle: updated.subTitle,
      tags: updated.tags,
      sourceDisplayName: comic.sourceDisplayName,
      fileSystemPath: comic.fileSystemPath ?? '',
      episodeFiles: comic.episodeFiles,
      downloadedEps: comic.downloadedEps,
      eps: comic.eps,
      localCoverPath: comic.localCoverPath,
      localStorageExists: comic.localStorageExists,
      canDelete: comic.canDelete,
      aliases: comic.aliases,
      favoriteTarget: comic.favoriteTarget,
      comicSize: comic.comicSize,
      sourceDbPath: comic.sourceDbPath,
      sourceDbId: comic.sourceDbId,
      sourceDirectory: comic.sourceDirectory,
      sourceDbRowId: comic.sourceDbRowId,
      sourceRowJson: newJson,
      sourceRowTimeMillis: comic.sourceRowTimeMillis,
    )..time = comic.time;
    if (mounted) {
      setState(() {
        _comic = refreshed;
      });
    }
    unawaited(_observeUntranslatedTags(refreshed));
    App.notifyLocalDataChanged();
    return true;
  }

  Future<void> _showTitleActionsMenu(Offset position) async {
    final comic = _comic;
    final overlay = Overlay.of(context).context.findRenderObject();
    if (overlay is! RenderBox) {
      return;
    }
    final localPosition = overlay.globalToLocal(position);
    final size = overlay.size;
    final dx = localPosition.dx.clamp(0.0, size.width);
    final dy = localPosition.dy.clamp(0.0, size.height);
    // 89 §15 T8：除旧四源原生分支外，JS 源 / venera 写回内置源行也能走统一详情更新。
    final showUpdateInfo = supportsLocalItemUpdateInfo(comic);
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        dx,
        dy,
        size.width - dx,
        size.height - dy,
      ),
      items: [
        PopupMenuItem<String>(
          value: 'copy_title',
          child: Text('复制标题'.tl),
        ),
        if (showUpdateInfo)
          PopupMenuItem<String>(
            value: 'update_info',
            child: Text('更新信息'.tl),
          ),
      ],
    );
    if (!mounted || action == null) {
      return;
    }
    switch (action) {
      case 'copy_title':
        _copyText(comic.name);
        break;
      case 'update_info':
        await _onUpdateInfo();
        break;
    }
  }

  Widget _buildActionItem(String title, IconData icon, VoidCallback? onTap) {
    return InkWell(
      onTap: onTap,
      borderRadius: const BorderRadius.all(Radius.circular(8)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 72, minHeight: 72),
        child: SizedBox(
          width: 72,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(4, 12, 4, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: 24,
                  color: Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(height: 8),
                Text(
                  title.tl,
                  textAlign: TextAlign.center,
                  softWrap: true,
                  style: const TextStyle(fontSize: 12),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 漫画分支的推荐卡片。
  ///
  /// [pool] 是**当前页切片**（`pageRecommendations` 的 item 列表），只用于
  /// `_openLocalRecommendation` 的点击路由（与 Pixiv 分支同签名）。
  ///
  /// ⚠️ **禁止传 `_localItems`**：那是全库、含所有来源，等于把串源入口重新打开
  /// （哪怕当前分支的条目已保证非 Pixiv，也不能留这个口子）。本分支实际用不到
  /// `pool`（条目已保证非 Pixiv，`_openLocalRecommendation` 走 `App.pushInner`
  /// 分支），保留形参只为两处调用同签名、将来不必再改签名。
  Widget _recommendationTile(
      _LocalRecommendation recommendation, List<DownloadedItem> pool) {
    final item = recommendation.item;
    final remoteProvider = item is RemoteLibraryComicItem
        ? item.coverImageProvider
        : item is RemoteLibraryRootItem
            ? item.coverImageProvider
            : null;
    final author = _recommendationAuthor(item);
    final targets = _historyTargetsFor(item);
    return WorkCoverBuilder(
      identity: (item.id, item.localCoverPath, item.fileSystemPath),
      resolve: () {
        if (remoteProvider != null) return Future.value(remoteProvider);
        return resolveWorkCover(
          candidates: [item.id, ...targets],
          exactLocalId: item.id,
          fallbackCover: item.localCoverPath ?? '',
          headersBuilder: (_) => null,
        );
      },
      builder: (context, coverProvider) => InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _openLocalRecommendation(item, pool),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 18, 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 76,
                height: 112,
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                clipBehavior: Clip.antiAlias,
                child: coverProvider != null
                    ? Image(
                        image: coverProvider,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) =>
                            const Icon(Icons.image_not_supported),
                      )
                    : const Icon(Icons.image_not_supported),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 14, fontWeight: FontWeight.w500),
                    ),
                    const SizedBox(height: 4),
                    if (author.isNotEmpty)
                      Text(
                        author,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    const Spacer(),
                    Text(
                      _displayIdFor(item),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.outline),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      recommendation.reason,
                      style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.primary),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pixivIdentity = PixivLocalIdentity.fromItem(_comic);
    if (pixivIdentity != null) return _buildPixivLocalDetail(pixivIdentity);
    final comic = _comic;
    final description = _getDescription();
    final history = _historyFor(comic);
    final infoGroups = _buildInfoGroups();
    final infoRows = buildLocalDetailInfoRows(infoGroups);
    final recommendations = _buildRecommendations();
    final start = recommendations.isEmpty
        ? 0
        : (_recommendationPage * _recommendationPageSize) %
            recommendations.length;
    final pageRecommendations =
        recommendations.skip(start).take(_recommendationPageSize).toList();

    Widget page = Scaffold(
      body: NotificationListener<OverscrollNotification>(
        onNotification: (notification) => _handleRecommendationOverscroll(
          notification,
          recommendations.length,
        ),
        // 点击空白/非文字处清除封面旁标题/作者选中态：点击时让 SelectableText 失焦，
        // translucent 不挡子级点击/滚动/长按选中。
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: () => FocusScope.of(context).unfocus(),
          child: SmoothCustomScrollView(
            controller: _scrollController,
            slivers: [
              SliverAppBar(
                pinned: true,
                title: AnimatedOpacity(
                  opacity: _showAppbarTitle ? 1 : 0,
                  duration: const Duration(milliseconds: 200),
                  child: Text(
                    comic.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                actions: [
                  Builder(
                    builder: (buttonContext) => IconButton(
                      tooltip: '更多'.tl,
                      icon: const Icon(Icons.more_horiz),
                      onPressed: () {
                        // 参考 _showTextActionsAt 的坐标定位写法：取按钮的
                        // RenderBox 全局位置构造菜单弹出坐标（按钮左下角）。
                        final renderBox =
                            buttonContext.findRenderObject() as RenderBox?;
                        if (renderBox == null) return;
                        final position = renderBox.localToGlobal(
                          Offset(0, renderBox.size.height),
                        );
                        _showTitleActionsMenu(position);
                      },
                    ),
                  ),
                ],
              ),
              SliverToBoxAdapter(child: _buildComicInfo(context, history)),
              _sectionHeader('信息'),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final row in infoRows)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 2),
                          child: Wrap(
                            children: [
                              for (final group in row) ...[
                                _infoCard(
                                  group.localizeName
                                      ? group.name.tl
                                      : group.name,
                                  title: true,
                                ),
                                for (final value in group.values)
                                  _infoCard(
                                    value.displayText,
                                    rawSearchValue: group.isTagGroup
                                        ? value.effectiveRawValue
                                        : null,
                                    rawNamespace: group.isTagGroup
                                        ? value.rawNamespace
                                        : '',
                                  ),
                              ],
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              ..._buildEpisodes(context),
              ..._buildIntroduction(description),
              ..._buildRecommendationSlivers(
                pageRecommendations,
                recommendations.length,
              ),
              SliverPadding(
                padding: EdgeInsets.only(
                  bottom: MediaQuery.of(context).padding.bottom + 24,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (_isDeleteOperationRunning) {
      page = Stack(
        fit: StackFit.expand,
        children: [
          page,
          Positioned.fill(child: _buildDeleteProgressOverlay()),
        ],
      );
    }
    return PopScope(
      canPop: !_isDeleteOperationRunning,
      child: page,
    );
  }

  Widget _buildComicInfo(BuildContext context, dynamic history) {
    final comic = _comic;
    final author = comic is LocalLibraryComicItem
        ? resolveDownloadedAuthorsFromRecord(
            comic.originalId,
            comic.sourceRowJson ?? '',
            fallback: comic,
          ).join(', ')
        : resolveDownloadedAuthors(comic).join(', ');
    final canContinue = history != null && (history.ep > 0 || history.page > 0);
    return LayoutBuilder(builder: (context, constraints) {
      final compact = constraints.maxWidth < 500;
      Widget infoValue(
        String displayText, {
        String? rawSearchValue,
        TextStyle? style,
      }) {
        final isPlaceholder = _isPlaceholderInfoValue(displayText);
        final value = Align(
          alignment: Alignment.centerLeft,
          child: Text(
            displayText,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: style,
          ),
        );
        if (isPlaceholder) {
          return value;
        }
        final keyword = _localInfoSearchKeyword(
          displayText: displayText,
          rawSearchValue: rawSearchValue,
        );
        return InfoValueAction(
          data: InfoValueData(
            displayText: displayText,
            rawSearchValue: rawSearchValue ?? displayText,
          ),
          onSearch:
              keyword.isEmpty ? null : () => _openRecommendationSearch(keyword),
          child: value,
        );
      }

      final actions = Wrap(
        alignment: compact ? WrapAlignment.center : WrapAlignment.start,
        children: [
          if (canContinue)
            _buildActionItem('继续阅读', Icons.menu_book,
                () => _onRead(ep: history.ep, page: history.page)),
          _buildActionItem(
            '从头开始',
            Icons.not_started_outlined,
            () => _onRead(ep: comic.eps.length > 1 ? 1 : 0),
          ),
          _buildActionItem('分享', Icons.share, () => _copyText(comic.name)),
          if (supportsVisitOnline(_comic))
            _buildActionItem(
              '在线详情',
              _isCheckingOnline ? Icons.hourglass_top : Icons.public,
              _isCheckingOnline ? null : _onVisitOnline,
            ),
          if (PixivAuthorDestination.fromDownloadedItem(comic)
              case final destination?)
            PixivAuthorLink(destination: destination, compact: true),
          if (comic case LocalLibraryComicItem(canForgetArchivePassword: true))
            _buildActionItem(
              '忘记密码',
              Icons.lock_reset_outlined,
              _onForgetArchivePassword,
            ),
          if (_canDeleteComic)
            _buildActionItem('删除下载', Icons.delete_outline, _onDelete),
        ],
      );

      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 8, 18, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildCover(context, 102, 136),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SelectableText(
                        comic.name.trim(),
                        style: const TextStyle(fontSize: 18),
                      ),
                      if (author.trim().isNotEmpty) ...[
                        const SizedBox(height: 8),
                        SelectableText(
                          author,
                          style: const TextStyle(fontSize: 14),
                        ),
                      ],
                      const SizedBox(height: 8),
                      infoValue(
                        _sourceLabel,
                        rawSearchValue: comic.sourceDisplayName,
                        style: const TextStyle(fontSize: 12),
                      ),
                      const SizedBox(height: 8),
                      infoValue(
                        _formatSize(comic.comicSize),
                        rawSearchValue: comic.comicSize?.toString(),
                        style: const TextStyle(fontSize: 12),
                      ),
                      if (!compact)
                        Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: actions),
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (compact)
            Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: actions),
        ],
      );
    });
  }

  bool _canToggleChapterNumber(DownloadedItem comic) {
    if (comic is LocalLibraryComicItem) {
      return comic.isArchiveItem ||
          (comic.sourceDisplayName == '合集图集' && comic.eps.length > 1);
    }
    if (comic is RemoteLibraryComicItem) {
      return comic.isArchive ||
          (comic.isCustomLibraryRoot && comic.hasMultipleEpisodes);
    }
    return false;
  }

  bool _isCollectionShellAlbum(DownloadedItem comic) {
    if (comic is LocalLibraryComicItem) {
      return comic.sourceDisplayName == '合集图集';
    }
    if (comic is RemoteLibraryComicItem) {
      return comic.metadataSourceDisplayName.trim() == '合集图集';
    }
    return false;
  }

  String _stripCollectionShellPrefix(DownloadedItem comic, String title) {
    if (!_isCollectionShellAlbum(comic)) {
      return title;
    }
    final itemTitle = comic.name.trim();
    final normalizedTitle = title.trim();
    if (itemTitle.isEmpty || !normalizedTitle.startsWith(itemTitle)) {
      return title;
    }
    final rest = normalizedTitle.substring(itemTitle.length).trimLeft();
    final cleaned =
        rest.replaceFirst(RegExp(r'^[\s/_\\\-—:：]+'), '').trimLeft();
    return cleaned.isEmpty ? title : cleaned;
  }

  String _chapterNumberDisplayName({
    required int index,
    required int episodeIndex,
    required String title,
  }) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) {
      return '${episodeIndex > 0 ? episodeIndex : index + 1}';
    }
    if (RegExp(r'^(第\s*)?\d+\s*(章|话|集|回)?([\s._-]+|$)').hasMatch(trimmed)) {
      return trimmed;
    }
    return '${episodeIndex > 0 ? episodeIndex : index + 1} $trimmed';
  }

  List<String> _chapterDisplayNamesFor(DownloadedItem comic) {
    if (comic is LocalLibraryComicItem && comic.isArchiveItem) {
      return LocalLibraryManager.archiveDisplayChapterNames(comic);
    }
    if (comic is LocalLibraryComicItem && comic.sourceDisplayName == '合集图集') {
      final titles = comic.eps
          .map((title) => _stripCollectionShellPrefix(comic, title))
          .toList(growable: false);
      if (!readArchiveUseChapterNumber()) {
        return titles;
      }
      return List<String>.generate(titles.length, (index) {
        return _chapterNumberDisplayName(
          index: index,
          episodeIndex: index + 1,
          title: titles[index],
        );
      });
    }
    if (comic is RemoteLibraryComicItem) {
      final titles = comic.eps
          .map((title) => _stripCollectionShellPrefix(comic, title))
          .toList(growable: false);
      if (!comic.isArchive && !comic.isCustomLibraryRoot) {
        return titles;
      }
      if (!readArchiveUseChapterNumber()) {
        return titles;
      }
      return List<String>.generate(titles.length, (index) {
        final episodeIndex = index < comic.episodesData.length
            ? comic.episodesData[index].index
            : index + 1;
        return _chapterNumberDisplayName(
          index: index,
          episodeIndex: episodeIndex,
          title: titles[index],
        );
      });
    }
    return comic.eps;
  }

  List<Widget> _buildEpisodes(BuildContext context) {
    final comic = _comic;
    if (comic.eps.isEmpty) return const [];
    var length = comic.eps.length;
    if (!_showFullEps) length = math.min(length, 20);
    final LocalLibraryComicItem? archiveComic =
        comic is LocalLibraryComicItem && comic.isArchiveItem ? comic : null;
    final archiveItem = archiveComic != null;
    final canToggleChapterNumber = _canToggleChapterNumber(comic);
    final canToggleFullEps = comic.eps.length > 20;
    final displayNames = _chapterDisplayNamesFor(comic);

    return [
      SliverToBoxAdapter(
        child: Column(
          children: [
            const Divider(),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18),
              child: Row(
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        Text(
                          '章节'.tl,
                          style: const TextStyle(
                            fontWeight: FontWeight.w500,
                            fontSize: 18,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            '共${comic.eps.length}章'.tl,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context)
                                .textTheme
                                .bodyMedium
                                ?.copyWith(
                                  color: Theme.of(context).colorScheme.outline,
                                ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (canToggleChapterNumber) ...[
                    Text('序号'.tl, style: Theme.of(context).textTheme.bodySmall),
                    Transform.scale(
                      scale: 0.8,
                      child: Switch(
                        value: readArchiveUseChapterNumber(),
                        onChanged: (v) async {
                          await writeArchiveUseChapterNumber(v);
                          setState(() {});
                        },
                      ),
                    ),
                    const SizedBox(width: 4),
                  ],
                  Tooltip(
                    message: '排序'.tl,
                    child: IconButton(
                      icon: const Icon(Icons.swap_vert),
                      onPressed: () =>
                          setState(() => _reverseEpsOrder = !_reverseEpsOrder),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      const SliverPadding(padding: EdgeInsets.all(6)),
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        sliver: SliverGrid(
          delegate: SliverChildBuilderDelegate(
            childCount: length,
            (context, i) {
              final index = _reverseEpsOrder ? comic.eps.length - i - 1 : i;
              final isDownloaded = archiveItem ||
                  comic.downloadedEps.contains(index) ||
                  !comic.canDelete;
              final readEp = comic.eps.length > 1 ? index + 1 : 0;
              return Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
                child: InkWell(
                  borderRadius: const BorderRadius.all(Radius.circular(16)),
                  onTap: isDownloaded ? () => _onRead(ep: readEp) : null,
                  onLongPress: comic.canDelete && !archiveItem && isDownloaded
                      ? () => _onDeleteEpisode(index)
                      : null,
                  child: Material(
                    elevation: 5,
                    color: Theme.of(context).colorScheme.surface,
                    surfaceTintColor: Theme.of(context).colorScheme.surfaceTint,
                    borderRadius: const BorderRadius.all(Radius.circular(12)),
                    shadowColor: Colors.transparent,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      child: Center(
                        child: Text(
                          index < displayNames.length
                              ? displayNames[index]
                              : comic.eps[index],
                          maxLines: 1,
                          textAlign: TextAlign.center,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: isDownloaded
                                ? null
                                : Theme.of(context).colorScheme.outline,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 200,
            mainAxisExtent: 48,
          ),
        ),
      ),
      if (canToggleFullEps)
        SliverToBoxAdapter(
          child: Align(
            alignment: Alignment.center,
            child: FilledButton.tonal(
              style: ButtonStyle(
                shape: WidgetStateProperty.all(
                  const RoundedRectangleBorder(
                    borderRadius: BorderRadius.all(Radius.circular(8)),
                  ),
                ),
              ),
              onPressed: () => setState(() => _showFullEps = !_showFullEps),
              child: Text(
                _showFullEps ? '收起'.tl : '${'显示全部'.tl} (${comic.eps.length})',
              ),
            ),
          ),
        ),
    ];
  }

  List<Widget> _buildIntroduction(String? description) {
    if (description == null || description.isEmpty) return const [];
    return [
      const SliverPadding(padding: EdgeInsets.all(5)),
      _sectionHeader('简介'),
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 10, 18, 0),
          child: SelectableText(description),
        ),
      ),
      const SliverPadding(padding: EdgeInsets.all(5)),
    ];
  }

  /// 空推荐态文案按 scope 选（068 §5.1 第 8 条）。
  ///
  /// 三种形态各有各的说法，用户才知道「没推荐」到底是因为什么：
  /// 远程 → 远程内容；图集 → 本地图集；其余 → 本地漫画。
  ///
  /// 远程判据仍是 `is RemoteLibraryComicItem`（与改动前一致，远程条目的 scope
  /// 标签本来就可能为空、不能反推展示名）；图集判据用 scope，与候选过滤用的是
  /// **同一个值**，文案不会与过滤脱节。
  String _emptyRecommendationMessage() {
    if (_comic is RemoteLibraryComicItem) {
      return '暂无可推荐的远程内容'.tl;
    }
    final scope = _scopeOf(_comic);
    if (scope.kind == LocalDetailRecommendationKind.album) {
      return '暂无可推荐的本地图集'.tl;
    }
    return '暂无可推荐的本地漫画'.tl;
  }

  List<Widget> _buildRecommendationSlivers(
    List<_LocalRecommendation> recommendations,
    int total,
  ) {
    if (normalizeLocalDetailRecommendationMode(
          appdata.settings[localDetailRecommendationSettingIndex],
        ) ==
        '5') {
      return const [];
    }
    if (recommendations.isEmpty) {
      return [
        _sectionHeader(
          '相关推荐',
          trailing: IconButton(
            tooltip: '设置'.tl,
            icon: const Icon(Icons.tune),
            onPressed: _showRecommendationSettings,
          ),
        ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 12, 18, 0),
            child: Text(_emptyRecommendationMessage()),
          ),
        ),
      ];
    }

    // pool 在 delegate **外**算一次：它只依赖 recommendations，不依赖 index。
    // 写在 builder 里会每个 tile 重建一次 List（n≤10 虽可接受但没必要）。
    final pool = recommendations.map((v) => v.item).toList(growable: false);
    final delegate = SliverChildBuilderDelegate(
      (context, index) => _recommendationTile(recommendations[index], pool),
      childCount: recommendations.length,
    );

    return [
      _sectionHeader(
        '相关推荐',
        trailing: IconButton(
          tooltip: '设置'.tl,
          icon: const Icon(Icons.tune),
          onPressed: _showRecommendationSettings,
        ),
      ),
      const SliverPadding(padding: EdgeInsets.all(5)),
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        sliver: SliverGrid(
          delegate: delegate,
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 520,
            mainAxisExtent: 136,
          ),
        ),
      ),
      if (total > _recommendationPageSize)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Center(
              child: FilledButton.tonalIcon(
                onPressed: () => _showNextRecommendationPage(total),
                icon: const Icon(Icons.keyboard_double_arrow_up),
                label: Text('下一组推荐'.tl),
              ),
            ),
          ),
        ),
    ];
  }
}

class _CoverPreviewPage extends StatelessWidget {
  const _CoverPreviewPage({
    required this.imageProvider,
    required this.heroTag,
  });

  final ImageProvider<Object> imageProvider;
  final String heroTag;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('图片'.tl),
      ),
      body: Hero(
        tag: heroTag,
        child: PhotoView(
          minScale: PhotoViewComputedScale.contained * 0.9,
          imageProvider: imageProvider,
          filterQuality: FilterQuality.medium,
          loadingBuilder: (context, event) {
            return const ColoredBox(
              color: Colors.black,
              child: Center(child: CircularProgressIndicator()),
            );
          },
          errorBuilder: (context, error, stackTrace, retry) {
            return ColoredBox(
              color: Colors.black,
              child: Center(
                child: IconButton(
                  tooltip: '重试'.tl,
                  color: Colors.white,
                  icon: const Icon(Icons.refresh),
                  onPressed: retry,
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
