/// 历史记录（「我」页最近 20 条 + 历史页网格）的**唯一**打开入口。
///
/// 背景见 044 计划：两页此前的 `_openComic*` 只查「本地下载 / 远程库」，
/// 未命中就报「未找到该漫画」，**完全没有按来源进在线详情页的分支**；
/// 命中本地时又直接 `createReadingPage`，跳过了详情页。
///
/// 本文件把「解析打开目标」收敛成两段：
/// 1. [resolveHistoryOpenTarget]：先按本地/远程库查已下载条目（顺序与旧实现一致，
///    每一步的异常都按「未命中」吞掉，尤其是**未配置远程服务时远程查询会抛**）；
/// 2. [decideHistoryOpenTarget]：纯函数，按 `HistoryType` / `declarative:` target
///    决定进本地详情页、在线详情页，还是给出明确的不可用原因。
///
/// 052 在同一入口里再加一层"怎么去"的分层，三者的职责边界**不可混用**：
/// - `resolveHistoryOpenTarget` / `decideHistoryOpenTarget`（044）：**去哪儿**
///   （本地详情 / 在线详情 / 不可用），一行都不改；
/// - `decideHistoryOpenAction`（052）：**怎么去**（进详情页 / 直接阅读 / 先询问），
///   只吃纯参数，便于单测；
/// - [openHistoryTarget]（唯一入口）：读设置 → 决策 → 执行，也负责「每次询问」
///   的底部菜单与「直接阅读」前的历史行确保。
///
/// 两页只调用 [openHistoryTarget]，不再各自维护一份分发逻辑。
library;

import 'package:flutter/material.dart';
import 'package:collection/collection.dart' show IterableExtension;

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/declarative_identity.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/favorite_source_id.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/history_open_mode.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
// 打开候选链（与收藏页共用同一份构造逻辑，见该文件头注释）。
import 'package:picakeep/foundation/source_open_candidates.dart';
import 'package:picakeep/network/base_comic.dart';
// 页面层保留了同名的 `extractJmNumericId` / `extractNhentaiNumericId`
// （见 favorite_source_id.dart 顶注），这里只用 LocalComicDetailPage，
// 隐藏这两个符号避免与本文件的归一化函数来源产生歧义。
import 'package:picakeep/pages/local_comic_detail_page.dart'
    hide extractJmNumericId, extractNhentaiNumericId;
import 'package:picakeep/pages/online_comic/declarative_comic_page.dart';
import 'package:picakeep/tools/read_history_helper.dart';
import 'package:picakeep/tools/translations.dart';

/// 历史条目的打开目标。
sealed class HistoryOpenTarget {
  const HistoryOpenTarget();
}

/// 本地/远程库命中：进本地详情页（阅读是详情页里的动作）。
class HistoryOpenLocal extends HistoryOpenTarget {
  const HistoryOpenLocal(this.item);

  final DownloadedItem item;
}

/// 在线条目：进对应源的详情页，由详情页再决定阅读。
class HistoryOpenOnline extends HistoryOpenTarget {
  const HistoryOpenOnline(this.sourceKey, this.page, {this.notice});

  final String sourceKey;
  final Widget page;

  /// 打开成功但需要补一条提示的说明（如 R18 开关未打开、已改用 JS 源）。
  ///
  /// 与收藏侧 `FavoriteOpenOnline.notice` 同语义：只用于「内容相关」的降级提醒，
  /// 普通降级（JS 未装 → 内置兜底）不提示。投递由打开方在新路由里完成
  /// （见 `_HistoryOpenNoticeScope`），因为 push 之后旧页的 ScaffoldMessenger
  /// 上下文不再是提示的可靠宿主。
  final String? notice;
}

/// 无法打开：必须给用户一条明确提示，不做静默失败。
class HistoryOpenUnavailable extends HistoryOpenTarget {
  const HistoryOpenUnavailable(this.reason);

  final String reason;
}

/// 本地条目"必须先解锁才能读"的两种情形。
enum HistoryLocalReadHint {
  none,

  /// 远程库加密包：`LocalComicDetailPage._onRead` 会弹解锁框
  /// （`local_comic_detail_page.dart:1516-1541`）。
  remoteArchiveLocked,

  /// 本地加密压缩包：详情页**没有**解锁入口，唯一入口在「本地漫画」页
  /// （`local_library_page.dart:2250-2283`）。
  localArchiveLocked,
}

/// 052：历史点击的**执行动作**（与 044 的 [HistoryOpenTarget] 是两个层次：
/// target 回答"去哪儿"，action 回答"怎么去"）。
sealed class HistoryOpenAction {
  const HistoryOpenAction();
}

/// 进详情页（本地详情 / 在线详情），可带一条提示。
class HistoryOpenShowDetail extends HistoryOpenAction {
  const HistoryOpenShowDetail(this.target, {this.notice});

  final HistoryOpenTarget target; // HistoryOpenLocal | HistoryOpenOnline
  final String? notice;
}

/// 直接进阅读器并定位到 [ep]/[page]。
class HistoryOpenReadNow extends HistoryOpenAction {
  const HistoryOpenReadNow(this.item, this.ep, this.page);

  final DownloadedItem item;
  final int ep;
  final int page;
}

/// 先弹底部菜单；[position] 为 null 表示不提供「继续阅读」。
class HistoryOpenAsk extends HistoryOpenAction {
  const HistoryOpenAsk(
    this.target, {
    this.position,
    this.hint = HistoryLocalReadHint.none,
  });

  final HistoryOpenTarget target; // HistoryOpenLocal | HistoryOpenOnline
  final ({int ep, int page})? position;
  final HistoryLocalReadHint hint;
}

/// 明确提示不可用（三档一致，绝不弹菜单）。
class HistoryOpenTellUnavailable extends HistoryOpenAction {
  const HistoryOpenTellUnavailable(this.reason);

  final String reason;
}

/// 测试接缝：替换真正的 push 动作，只捕获页面构造器，避免挂载会发网络请求的
/// 详情页。生产环境保持 `null`，走 [App.pushInner]。
@visibleForTesting
HistoryPagePusher? debugHistoryPagePusher;

/// 测试接缝：伪造本地/远程库查询结果（`null` 表示未命中）。
@visibleForTesting
Future<DownloadedItem?> Function(History item)? debugResolveDownloadedItem;

/// 测试接缝：观察"这一跳决定执行了什么动作"，**不改变**执行结果。
///
/// Widget 测试用它判定"进阅读器还是详情页"，从而不必真的构造阅读器
/// （`ComicReadingPage` 构造会 `StateController.put`、按来源派生会话内翻页方式
/// （不写 `settings[9]`）、并 `unawaited` 观察器，见 `comic_reading_page.dart`）。
@visibleForTesting
void Function(HistoryOpenAction action)? debugHistoryOpenActionObserver;

void _observe(HistoryOpenAction action) =>
    debugHistoryOpenActionObserver?.call(action);

typedef HistoryPagePusher = Future<void> Function(Widget Function() page);

Future<void> _push(Widget Function() page) async {
  final pusher = debugHistoryPagePusher;
  if (pusher != null) {
    await pusher(page);
    return;
  }
  await App.pushInner<void>(page);
}

/// 显示失败/不可用提示。
///
/// 走 [App.globalContext]：`openHistoryTarget` 在多个 `await` 之后才提示，
/// 用调用页面的 `context` 会触发 `use_build_context_synchronously`，且页面
/// 可能已被销毁。全局 context 解析到同一个 `ScaffoldMessenger`，提示仍显示在
/// 当前页面上（与 `local_favorites.dart` 的 `_notify` 同一口径）。
void _notify(String message) {
  final ctx = App.globalContext;
  if (ctx == null || !ctx.mounted) return;
  ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(
    SnackBar(content: Text(message)),
  );
}

/// 纯决策：只吃 [localItem]（本地/远程库查询结果），不碰 IO，便于单测。
///
/// **顺序不可调整**：
/// 1. 本地优先（历史 target 与下载 id 形态不同，靠 `candidateDownloadIds()` 桥接；
///    先看 type 会把已下载条目错误送去在线详情页）；
/// 2. 声明式必须在候选链之前（它按 `installationId` 精确匹配，候选链只按站点，
///    表达不了「旧安装身份不得被同名重装接管」这条约束）；
/// 3. localAlbum 在本地未命中时给「已不在资料库」；
/// 4. 之后才判空 target；
/// 5. 其余内置/JS/自定源一律走**候选链**（与收藏页共用
///    `buildSourceOpenCandidates`）：按优先度设置先试内置或先试 JS，同站点
///    双向降级，全部不可用时合并原因。**禁止**再按 `HistoryType` 手写 switch
///    （`HistoryType` 与 `FavoriteType` 编号不通用，收藏 8=komiic、历史 8=pixiv）。
///
/// 历史侧**不再**对 hitomi/htmanga 硬编码「本版本没有该来源」：本仓确实没有它们
/// 的内置实现，但用户可能装了同站点的 JS 源，硬拒会让历史条目永远打不开。
@visibleForTesting
HistoryOpenTarget decideHistoryOpenTarget(
  History item, {
  DownloadedItem? localItem,
}) {
  if (localItem != null) {
    return HistoryOpenLocal(localItem);
  }

  final declared = parseDeclarativeReference(item.target);
  if (declared != null) {
    return _decideDeclarative(declared);
  }

  if (item.type == HistoryType.localAlbum) {
    return const HistoryOpenUnavailable('本地漫画已不在资料库中，无法打开');
  }

  final raw = item.target.trim();
  if (raw.isEmpty) {
    return const HistoryOpenUnavailable('历史记录缺少作品标识，无法打开');
  }

  // `other` 是「托管下载 / 其它来源」的占位类型，不是任何真实站点：
  // 不生成候选，直接给改造前的文案（避免出现「JS 源「other」未安装」这种
  // 把人引到错误方向的提示）。放在「空 target」之后，保持改造前的判读顺序。
  if (item.type == HistoryType.other) {
    return const HistoryOpenUnavailable('未找到该漫画的在线来源，无法打开');
  }

  // 历史域（[SourceTypeDomain.history]）：**不能**复用收藏域的解释口径，
  // 两侧枚举值编号不同（收藏 8=komiic / 历史 8=pixiv，收藏 6=nhentai /
  // 历史 6=other），传错域会把历史条目送到别的源。
  final candidates = buildSourceOpenCandidates(
    domain: SourceTypeDomain.history,
    typeValue: item.type.value,
    sources: ComicSource.sources,
    settings: appdata.settings,
  );
  if (candidates.isEmpty) {
    // 没有任何站点信息（如历史侧 `other`）：保持改造前的文案。
    return const HistoryOpenUnavailable('未找到该漫画的在线来源，无法打开');
  }

  final failures = <String>[];
  SourceOpenCandidate? r18BlockedBuiltIn;
  for (final candidate in candidates) {
    final unavailableReason = candidate.unavailableReason;
    if (unavailableReason != null) {
      failures.add(unavailableReason);
      if (candidate.r18Blocked) {
        r18BlockedBuiltIn ??= candidate;
      }
      continue;
    }
    final source = ComicSource.find(candidate.sourceKey);
    if (source == null) {
      failures.add('${candidate.label}未安装');
      continue;
    }
    if (!source.isEnabled) {
      // 候选可用性已统一判过停用；这里只是防御（`isEnabled` 可能在两次读之间变）。
      failures.add('「@name」已停用，请先在漫画源管理中启用'
          .tlParams({'name': source.name}));
      continue;
    }
    final builder = source.comicPageBuilder;
    if (builder == null) {
      failures.add(candidate.isBuiltIn
          ? '该来源暂不支持打开在线详情'
          : '${candidate.label}暂不支持打开在线详情');
      continue;
    }

    // id 归一必须**逐候选**做：每个源的标识形态不同（ehentai 要完整画廊链接、
    // jm/nhentai 要纯数字、pixiv 要数字），先归一后选源会把规则张冠李戴。
    final id = normalizeHistoryOnlineId(source.key, raw);
    if (id == null) {
      failures.add(_idUnavailableReason(source.key));
      continue;
    }

    final page = builder(CustomComic(
      item.title,
      item.subtitle,
      item.cover,
      id,
      const <String>[],
      '',
      source.key,
    ));
    // R18 开关未打开、内置源被隐藏却由其它源打开成功时仍要提示：用户明确要求
    // 「这时仍会提示开关未打开」，因为内容是否完整取决于那个开关。
    final notice =
        !candidate.isBuiltIn && r18BlockedBuiltIn != null
            ? r18FallbackNotice(r18BlockedBuiltIn, candidate)
            : null;
    return HistoryOpenOnline(source.key, page, notice: notice);
  }

  if (failures.isNotEmpty) {
    return HistoryOpenUnavailable(failures.join('；'));
  }
  return const HistoryOpenUnavailable('未找到该漫画的在线来源，无法打开');
}

HistoryOpenTarget _decideDeclarative(
  ({String installationId, String comicId}) declared,
) {
  // 只按 installationId 精确匹配：同名重装不得接管旧历史（宁可不打开也不猜）。
  final runtime = DeclarativeSources.runtimes.values
      .where((r) => r.installationId == declared.installationId)
      .firstOrNull;
  if (runtime == null) {
    return const HistoryOpenUnavailable('原自定义源安装已不可用，无法打开该条目');
  }
  final source = ComicSource.find(runtime.definition.key);
  if (source == null || !source.isEnabled) {
    return HistoryOpenUnavailable(
      '自定义源「@name」已停用，请先启用'.tlParams({'name': runtime.definition.name}),
    );
  }
  return HistoryOpenOnline(
    runtime.definition.key,
    DeclarativeComicPage(runtime, declared.comicId),
  );
}

/// 052：按设置档位与 044 的目标，决定"怎么去"。
///
/// 纯函数：模式与解锁提示都由调用方传入，不读 `appdata`、不碰 IO。
/// 顺序**不可调整**：`Unavailable` 必须最先判——失效条目只提示、绝不弹菜单
/// （一个只有"取消"的菜单比直接提示更糟）。
@visibleForTesting
HistoryOpenAction decideHistoryOpenAction(
  History history,
  HistoryOpenTarget target,
  HistoryOpenMode mode, {
  HistoryLocalReadHint hint = HistoryLocalReadHint.none,
}) {
  switch (target) {
    case HistoryOpenUnavailable(:final reason):
      return HistoryOpenTellUnavailable(reason);

    case HistoryOpenOnline():
      // 在线未下载**不可能**直读：ComicSource 只提供 comicPageBuilder，
      // 没有"从作品 id 造 ReadingData"的通用构造器，阅读必须由详情页拉章节。
      return mode == HistoryOpenMode.ask
          ? HistoryOpenAsk(target)
          : HistoryOpenShowDetail(target);

    case HistoryOpenLocal(:final item):
      // 默认档逐字节等价 044：不加任何提示（含加密包）。
      if (mode == HistoryOpenMode.detailFirst) {
        return HistoryOpenShowDetail(target);
      }
      if (hint != HistoryLocalReadHint.none) {
        return mode == HistoryOpenMode.ask
            ? HistoryOpenAsk(target, hint: hint)
            : HistoryOpenShowDetail(target, notice: _hintNotice(hint));
      }
      final position = historyReadPosition(history, item);
      return mode == HistoryOpenMode.ask
          ? HistoryOpenAsk(target, position: position)
          : HistoryOpenReadNow(item, position.ep, position.page);
  }
}

String _hintNotice(HistoryLocalReadHint hint) {
  switch (hint) {
    case HistoryLocalReadHint.remoteArchiveLocked:
      return '该条目需要解压密码，已打开详情页';
    case HistoryLocalReadHint.localArchiveLocked:
      return '该条目是加密压缩包，请到「本地漫画」中解锁后再阅读';
    case HistoryLocalReadHint.none:
      return '';
  }
}

/// 本地条目是否需要先解锁；判定只看类型 + `needsArchivePassword`。
HistoryLocalReadHint _localReadHint(DownloadedItem item) {
  if (item is RemoteLibraryComicItem && item.needsArchivePassword) {
    return HistoryLocalReadHint.remoteArchiveLocked;
  }
  if (item is LocalLibraryComicItem && item.needsArchivePassword) {
    return HistoryLocalReadHint.localArchiveLocked;
  }
  return HistoryLocalReadHint.none;
}

/// 按 **source.key** 归一化在线作品标识。
///
/// 不用 `HistoryType.value`：下载侧等旧入口会写出 `HistoryType('pixiv'.hashCode)`、
/// `HistoryType('jm'.hashCode)` 这类 hash-type 行，它们由 `comicSourceForHistory`
/// 的 hash 反查命中同一个源；按 type 写死规则会把它们误判为"作品标识不可用"。
String? normalizeHistoryOnlineId(String sourceKey, String rawTarget) {
  // 历史 target 带本地命名空间，源脚本和内置源都只接收站点作品 ID。
  final raw = JsComicIdentity.comicIdFor(sourceKey, rawTarget);
  if (raw == null) return null;
  switch (sourceKey) {
    case 'ehentai':
      // 只接受 e-hentai/exhentai 域名下形如 /g/<gid>/<token> 的完整画廊链接；
      // 遗留 `gid-token` 缺少域名，不猜域名（见 favorite_source_id.dart）。
      return normalizeEhGalleryLink(raw);
    case 'jm':
      return extractJmNumericId(raw);
    case 'nhentai':
      return extractNhentaiNumericId(raw);
    case 'pixiv':
      return extractPixivNumericId(raw);
    // picacg 的 ObjectId、komiic 与其它自定义源的作品 id 都是原文即有效。
    default:
      return raw;
  }
}

String _idUnavailableReason(String sourceKey) {
  if (sourceKey == 'ehentai') {
    return '该历史记录的画廊链接不可用，无法打开在线详情';
  }
  return '该历史记录的作品标识不可用，无法打开在线详情';
}

/// 先查本地/远程库（顺序与旧实现、`OpenFavoriteComicHelper` 一致）。
///
/// 每一步都必须单独 try/catch，异常按"未命中"处理并继续下一步：
/// - 未配置远程服务时 `RemoteLibraryClient.fromCurrentSettings()` 会 **throw**
///   `RemoteLibraryDataSourceException`，不是返回 null；若把它当"打开失败"提示，
///   绝大多数用户仍然进不了在线详情页；
/// - 本地库初始化（路径/权限）异常同样不得阻断在线分支。
Future<DownloadedItem?> _resolveDownloadedItem(History item) async {
  final candidates = item.candidateDownloadIds();
  try {
    final local = await LocalLibraryManager().findByCandidates(candidates);
    if (local != null) return local;
  } catch (_) {}
  try {
    if (await LocalLibraryManager().shouldUseDirectCurrentDownloadManager()) {
      final dm = DownloadManager();
      await dm.init();
      final found = await dm.getComicOrNullFromCandidates(candidates);
      if (found != null) return found;
    }
  } catch (_) {}
  try {
    return await const RemoteLibraryDataSource().findByCandidates(candidates);
  } catch (_) {}
  return null;
}

/// 生产入口：先查本地库，再交给 [decideHistoryOpenTarget] 分发。
Future<HistoryOpenTarget> resolveHistoryOpenTarget(History item) async {
  final local =
      await (debugResolveDownloadedItem ?? _resolveDownloadedItem)(item);
  return decideHistoryOpenTarget(item, localItem: local);
}

/// 两页共用的唯一打开入口（044 路由 + 052 策略）。
///
/// 默认档（`'0'` 详情页优先）**逐字节等价** 044 的行为：打开成功后不得执行
/// `ensureHistoryBeforeRead`、不得改写 `item.target/title/cover/type`、不得碰
/// `history` 表。旧实现在内存里把 `item.target` 改成本地下载 id，会让后续多选
/// 删除按"改写后的 target"算候选而漏删原行。
///
/// **唯一的限定例外**：「直接阅读」档且用户确实要立刻打开阅读器时，会先调用
/// [ensureHistoryBeforeRead]（见 [_runHistoryOpenAction]）。原因：阅读器只按
/// `HistoryManager().findSync(readingData.id)` 写进度，而下载 id 与历史 target
/// 形态不同；不先迁移出一行，用户会"读了但历史不动"。默认档与详情页路径
/// **不会**走到这里。
Future<void> openHistoryTarget(BuildContext context, History item) async {
  HistoryOpenTarget target;
  try {
    target = await resolveHistoryOpenTarget(item);
  } catch (_) {
    _notify('打开历史记录失败，请稍后重试');
    return;
  }
  if (!context.mounted) return;

  final mode = historyOpenModeFromSetting(
    // 用 elementAtOrNull：极端启动路径下设置数组可能还没补齐，下标会抛 RangeError。
    appdata.settings.elementAtOrNull(historyOpenModeSettingIndex),
  );
  final hint = target is HistoryOpenLocal
      ? _localReadHint(target.item)
      : HistoryLocalReadHint.none;
  var action = decideHistoryOpenAction(item, target, mode, hint: hint);

  if (action is HistoryOpenAsk) {
    _observe(action);
    if (!context.mounted) return;
    final chosen = await _showHistoryOpenMenu(context, item, action);
    if (chosen == null) return; // 取消：不跳转、不提示
    if (!context.mounted) return; // 弹层 await 之后必须再判一次
    action = chosen;
  }
  _observe(action);
  await _runHistoryOpenAction(item, action);
}

/// 执行决策结果。第一个参数叫 `history`，避免与 [HistoryOpenAction] 里的
/// `DownloadedItem item` 混淆（同名会静默把下载条目当历史行传进去）。
Future<void> _runHistoryOpenAction(
  History history,
  HistoryOpenAction action,
) async {
  switch (action) {
    case HistoryOpenShowDetail(:final target, :final notice):
      if (notice != null) _notify(notice.tl);
      switch (target) {
        case HistoryOpenLocal(:final item):
          await _push(() => LocalComicDetailPage(comic: item));
        case HistoryOpenOnline(:final page, :final notice):
          // R18 之类的「内容相关降级提示」必须在**新路由内**投递：push 之后
          // 旧页面的 Scaffold 已被盖住，先提示再 push 会看不清。普通打开
          // （notice == null）保持逐字节原行为，不多包一层。
          await _push(() => notice == null
              ? page
              : _HistoryOpenNoticeScope(page: page, notice: notice));
        case HistoryOpenUnavailable():
          break; // 决策层不会产出这种组合；保持穷举
      }

    case HistoryOpenReadNow(:final item, :final ep, :final page):
      // 阅读器只在 findSync(readingData.id) 命中时才写进度；下载 id 与历史
      // target 形态不同，不先确保这一行就等于"读了不记进度"。
      //
      // 这是 044「打开成功后不得 ensureHistoryBeforeRead」契约的**限定例外**：
      // 只在"直接阅读"档、用户明确立刻要读时发生；默认档与详情页路径不走这里。
      try {
        await ensureHistoryBeforeRead(
          item,
          legacyTargets: history.candidateDownloadIds(),
        );
      } catch (e, s) {
        // 历史写库失败不得阻断阅读，但必须留痕（否则真机"进度没更新"无从排查）。
        try {
          LogManager.addLog(LogLevel.warning, 'HistoryOpen',
              'ensureHistoryBeforeRead failed: $e\n$s');
        } catch (_) {}
      }
      await _push(() => item.createReadingPage(ep: ep, page: page));

    case HistoryOpenTellUnavailable(:final reason):
      _notify(reason);

    case HistoryOpenAsk():
      break; // 决策层不会直接执行 Ask
  }
}

enum _HistoryAskChoice { detail, readNow }

/// 打开在线详情页后补一条提示（如 R18 开关未打开、已改用 JS 源打开）。
///
/// 为什么不用 [_notify] 提前发：`_notify` 走 `App.globalContext` 的
/// `ScaffoldMessenger`，push 之后旧页已被新路由盖住，提示会看不清或随旧
/// Scaffold 一起被替换。这里在新路由自己的 context 上首帧后发，归属新路由，
/// 提示叠在新页面之上。
///
/// 不阻塞打开：`build` 只返回 [page]；首帧前用户就退出时 `mounted == false`，
/// 直接跳过，不残留任何定时器。
class _HistoryOpenNoticeScope extends StatefulWidget {
  const _HistoryOpenNoticeScope({required this.page, required this.notice});

  final Widget page;
  final String notice;

  @override
  State<_HistoryOpenNoticeScope> createState() =>
      _HistoryOpenNoticeScopeState();
}

class _HistoryOpenNoticeScopeState extends State<_HistoryOpenNoticeScope> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(widget.notice)),
      );
    });
  }

  @override
  Widget build(BuildContext context) => widget.page;
}

/// 「每次询问」档的底部菜单；返回 `null` = 用户取消。
Future<HistoryOpenAction?> _showHistoryOpenMenu(
  BuildContext context,
  History item,
  HistoryOpenAsk ask,
) async {
  final position = ask.position;
  final choice = await showModalBottomSheet<_HistoryAskChoice>(
    context: context,
    useSafeArea: true,
    builder: (c) => SingleChildScrollView(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          title: Text(item.title),
          subtitle: Text('历史记录'.tl),
        ),
        ListTile(
          leading: const Icon(Icons.info_outline),
          title: Text('进入详情页'.tl),
          // 这里是**菜单项副标题**，不是详情页里的说明。
          subtitle: Text(switch (ask.hint) {
            HistoryLocalReadHint.remoteArchiveLocked =>
              '该条目需要解压密码，详情页会提示解锁'.tl,
            HistoryLocalReadHint.localArchiveLocked =>
              '加密压缩包需先在「本地漫画」中解锁'.tl,
            HistoryLocalReadHint.none => ask.target is HistoryOpenOnline
                ? '在线阅读需在详情页加载章节'.tl
                : '查看章节与操作'.tl,
          }),
          onTap: () => Navigator.pop(c, _HistoryAskChoice.detail),
        ),
        if (position != null)
          ListTile(
            leading: const Icon(Icons.menu_book),
            title: Text('继续阅读'.tl),
            subtitle: Text('第 @ep 话 · 第 @page 页'.tlParams({
              'ep': '${position.ep}',
              'page': '${position.page}',
            })),
            onTap: () => Navigator.pop(c, _HistoryAskChoice.readNow),
          ),
        ListTile(
          leading: const Icon(Icons.close),
          title: Text('取消'.tl),
          onTap: () => Navigator.pop(c),
        ),
      ]),
    ),
  );
  if (choice == null) return null;
  if (choice == _HistoryAskChoice.readNow && position != null) {
    final local = ask.target as HistoryOpenLocal;
    return HistoryOpenReadNow(local.item, position.ep, position.page);
  }
  return HistoryOpenShowDetail(
    ask.target,
    notice: ask.hint == HistoryLocalReadHint.none ? null : _hintNotice(ask.hint),
  );
}
