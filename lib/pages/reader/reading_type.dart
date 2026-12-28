part of pica_reader;

typedef ReadingType = ComicType;

enum ReadingMethod {
  leftToRight,
  rightToLeft,
  topToBottom,
  topToBottomContinuously,
  twoPage,
  twoPageReversed;

  bool get isTwoPage =>
      this == ReadingMethod.twoPage || this == ReadingMethod.twoPageReversed;

  bool get useComicImage =>
      this == ReadingMethod.topToBottomContinuously ||
      this == ReadingMethod.twoPage ||
      this == ReadingMethod.twoPageReversed;
}

/// 该来源是否应保留「按来源默认单页」的呈现。
///
/// **2026-12-06 起仅 `ComicType.pixiv` 返回 `true`，其余来源一律 `false`**：
/// 除 Pixiv 外的所有来源（venera 导入的 `local_download::` 条目、`ComicType.other`
/// 兜底桶、本地图集/压缩包、远程库、图片收藏等）一律共用公共 `settings[9]`，
/// 不存在任何「按来源默认单页」的派生。Pixiv 的阅读模式改由独立持久化值
/// `appdata.pixivReaderPageMode` 驱动（见 72 号计划），本函数对 Pixiv 返回
/// `true` 仅为兼容历史派生调用，阅读器已不依赖其派生结果（`reading_logic`
/// 对 Pixiv 直接读 prefs）。
///
/// 历史（41 §11 前）：本函数曾用 `ComicType.other` 桶做兜底，判据走
/// [readerReadingIsComic]/`custom_`/`local_album` 早退，最后对「无多话」兜底
/// 判单页（`return !(hasEp && eps.length > 1)`）——正是「最后兜底锁住、没持久化」
/// 的根因。该兜底与全部 other 桶分支已随「非 Pixiv 一律 false」失效并删除。
///
/// [readerReadingIsComic] 仍保留（画质开关使用），勿删。
bool readerSourcePrefersSinglePage({
  required ComicType comicType,
  required String sourceKey,
  required bool hasEp,
  required Map<String, String>? eps,
}) {
  if (comicType == ComicType.pixiv) return true;
  // 非 Pixiv 一律 false：共用公共 `settings[9]`（2026-12-06，41 §11）。
  // 原先的 other 桶分支（readerReadingIsComic / custom_ / local_album 早退，
  // 以及 `return !(hasEp && eps.length > 1)` 的最后兜底单页）自本条规则起
  // 全部不可达，已删除；行为等价于「所有非 Pixiv 都尊重全局」。
  return false;
}

/// 会话内有效阅读模式：`null` 表示沿用全局 `settings[9]`；
/// `'1'` 表示本次阅读按单页左→右呈现。
///
/// 只派生、不写 `appdata.settings`：这是修复"覆盖期把 '1' 写盘"的关键。
String? readerSessionPageModeFor({
  required ComicType comicType,
  required String sourceKey,
  required bool hasEp,
  required Map<String, String>? eps,
  required String globalPageMode,
}) {
  final preferSinglePage = readerSourcePrefersSinglePage(
    comicType: comicType,
    sourceKey: sourceKey,
    hasEp: hasEp,
    eps: eps,
  );
  if (!preferSinglePage) return null;
  if (globalPageMode == '1' || globalPageMode == '2') return null;
  return '1';
}
