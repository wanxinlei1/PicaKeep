/// 历史记录点击的打开方式（052）：纯定义 + 纯函数，不碰 IO / UI / `appdata`。
///
/// 分层：
/// - 本文件只回答"设置值是什么 / 直读落点在哪"；
/// - `pages/history_open.dart` 的 `decideHistoryOpenAction` 负责"怎么去"；
/// - `pages/history_open.dart` 的 `openHistoryTarget` 是唯一入口。
///
/// 索引裁决（方案 A，用户 2026-10-18 定稿；18 计划槽位重排后落新布局 140）：
/// 旧布局 177 是空占位（049 为 048 衍生下载刷新计划预留）、本项当时取旧
/// `settings[178]`。重排后该空占位落到新布局 109（109 仍属 048 衍生计划的书面
/// 预留，不得被本项或其他功能占用），本项使用新布局 140。
library;

import 'dart:math' as math;

import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_library.dart';

/// 历史记录点击的打开方式（新布局 140；旧布局 178）。
const int historyOpenModeSettingIndex = 140;

/// 详情页优先（默认）：与 044 已交付行为逐字节一致。
const String historyOpenModeDetailFirst = '0';

/// 直接阅读：本地/已下载条目直接进阅读器并定位历史进度。
const String historyOpenModeDirectRead = '1';

/// 每次询问：先弹底部菜单让用户选择。
const String historyOpenModeAsk = '2';

enum HistoryOpenMode { detailFirst, directRead, ask }

/// 精确匹配 `'0'`/`'1'`/`'2'`，其余（含 null、空串、带空白、大小写变体）回落 `'0'`。
///
/// 刻意**不** trim、不折叠大小写：设置数组里的合法值只由本应用的
/// `SelectSetting` 写入，任何其它形态都是脏数据，宁可回落默认也不能猜。
String normalizeHistoryOpenMode(String? raw) {
  switch (raw) {
    case historyOpenModeDetailFirst:
      return historyOpenModeDetailFirst;
    case historyOpenModeDirectRead:
      return historyOpenModeDirectRead;
    case historyOpenModeAsk:
      return historyOpenModeAsk;
    default:
      return historyOpenModeDetailFirst;
  }
}

HistoryOpenMode historyOpenModeFromSetting(String? raw) {
  switch (normalizeHistoryOpenMode(raw)) {
    case historyOpenModeDirectRead:
      return HistoryOpenMode.directRead;
    case historyOpenModeAsk:
      return HistoryOpenMode.ask;
    default:
      return HistoryOpenMode.detailFirst;
  }
}

/// 「直接阅读/继续阅读」的落点。
///
/// `downloadedEps` 的**基准按条目类型不同**，不能无条件 `+1`：
/// - 下载器系（picacg/JM/NH/自定义/Pixiv 单图）是 0 基
///   （`ReadingData.checkEpDownloaded` 用 ep-1；数据来源 `download_model.dart`
///   与 `online_download_manager.dart`）；
/// - [LocalLibraryComicItem] 是**1 基/混合**：多章目录与 zip 子目录的
///   `episodeFiles` key 从 1 开始、单章扁平目录 key 为 0
///   （`local_library_static.dart:196-205`，`local_library.dart:1057` 直接取 keys）；
/// - `RemoteLibraryComicItem.downloadedEps` 恒为 `const []`
///   （`remote_library_data_source.dart:774`）→ 天然跳过。
///
/// 固定顺序（不要"优化"）：
/// 1. page 收敛到 1；`maxPage` 是正数时做页数上界（阅读器写入 `logic.length`）；
/// 2. ep 收敛到 1；`eps.length` 是正数时先做章节数上界；
/// 3. 单话/单图（`eps.length <= 1`）统一落 ep=1；
/// 4. 本地库条目只做上界钳制，**禁止**按 0 基判"未下载"（否则历史 ep=1 会
///    被判成未下载、跳到第 2 章）；
/// 5. 其余类型按 0 基回退到"不高于目标的最近已下载话"。
({int ep, int page}) historyReadPosition(History item, DownloadedItem local) {
  var page = item.page > 0 ? item.page : 1;
  final maxPage = item.maxPage;
  if (maxPage != null && maxPage > 0 && page > maxPage) {
    page = maxPage;
  }

  var ep = item.ep > 0 ? item.ep : 1;
  final epCount = local.eps.length;
  if (epCount > 0 && ep > epCount) {
    ep = epCount;
  }
  if (epCount <= 1) {
    return (ep: 1, page: page);
  }
  if (local is LocalLibraryComicItem) {
    return (ep: ep, page: page);
  }

  final downloaded = local.downloadedEps;
  if (downloaded.isEmpty) {
    return (ep: ep, page: page);
  }
  if (downloaded.contains(ep - 1)) {
    return (ep: ep, page: page);
  }

  final below = downloaded.where((index) => index + 1 <= ep).toList();
  final targetIndex = below.isNotEmpty
      ? below.reduce(math.max)
      : downloaded.reduce(math.min);
  return (ep: targetIndex + 1, page: page);
}
