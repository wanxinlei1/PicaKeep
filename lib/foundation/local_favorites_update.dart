import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/runtime_ops.dart';
import 'package:picakeep/comic_source/js_source/storage_handlers.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/favorite_source_id.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:picakeep/foundation/venera_match_store.dart'
    show VeneraFavoriteWriteState, VeneraMatchMeta;
import 'package:picakeep/foundation/venera_match_sync.dart'
    show VeneraFavoriteUpdateMatchSync, VeneraFavoriteUpdateSyncResult;

import 'log.dart';
import 'local_favorites.dart';
import 'local_favorites_auto_update.dart';
import 'online_detail_tags.dart';

/// 单条本地收藏条目的"更新卡片信息"结果。
enum LocalFavoriteUpdateStatus {
  /// 成功写回本地库。
  updated,

  /// 该来源没有按 id 取详情的能力（无网络层 / 未实现），或条目缺少可用 id。
  unsupported,

  /// 网络请求或写回失败。
  failed,
}

/// 一条条目的更新结果，保留 [errorMessage] 以便结果摘要里说清"为什么没更新"。
class LocalFavoriteUpdateResult {
  const LocalFavoriteUpdateResult({
    required this.status,
    this.errorMessage,
  });

  final LocalFavoriteUpdateStatus status;
  final String? errorMessage;
}

/// 整批更新的统计摘要。
class LocalFavoriteUpdateReport {
  const LocalFavoriteUpdateReport({
    required this.total,
    required this.updated,
    required this.unsupported,
    required this.failed,
    required this.cancelled,
    this.firstErrorMessage,
    this.unchanged = 0,
  });

  final int total;
  final int updated;
  final int unsupported;
  final int failed;

  /// 记录存在且库内已与详情一致（无变化 = 幂等成功，**不算失败**）。89 §15 T8。
  final int unchanged;

  /// 用户中途取消时为 true（已更新的条目保留，剩余条目标记为未处理）。
  final bool cancelled;

  /// 第一条失败原因，供结果提示展示（不逐条罗列，避免提示过长）。
  final String? firstErrorMessage;

  bool get isEmpty => total == 0;
}

/// 「来源类型 key → 源 key」映射。
///
/// 六个内置源（Picacg / E-Hentai / JM / NHentai / Komiic / Pixiv）仍映射到
/// 各自的 sourceKey（由 `FavoriteData.loadComicInfo` 取详情）；已安装的 JS 源
/// 返回 `custom_js_<jsKey>`（由 `updateLocalFavoritesCardInfo` 直接用
/// `runtime.detail` 取详情，不依赖 `FavoriteData` 的登录能力）。其余来源
/// （hitomi / htmanga / copymanga / 未装 JS 源）归入 `unsupported`，不发请求。
///
/// Komiic 需要同时认运行期常量 8 与落库的 `'Komiic'.hashCode`（[FavoriteType]
/// 按 key 比较，两者不相等）；Pixiv 同理兼容 9 与 `'pixiv'.hashCode` 旧别名。
String? favoriteSourceKeyForType(int typeKey) {
  switch (typeKey) {
    case 0:
      return 'picacg';
    case 1:
      return 'ehentai';
    case 2:
      return 'jm';
    case 6:
      return 'nhentai';
    case 8:
      return 'komiic';
    case 9:
      return 'pixiv';
    default:
      if (typeKey == 'Komiic'.hashCode) return 'komiic';
      if (typeKey == 'pixiv'.hashCode) return 'pixiv';
      // 内置 type（如 7 / copyManga）与撞内置旧 hash（'copy_manga'.hashCode 等）
      // 保持不支持：避免同名 JS 源把内置收藏的「更新信息」导向 JS 源。
      if (ComicSourceTypeRegistry.isBuiltinOrLegacyFavoriteType(typeKey)) {
        return null;
      }
      // ⓪ 本地收藏写入经 storageTypeOf 把已装 JS 源的 type 归一成裸 jsKey 哈希
      // （真实落库形态，例如 'jstest'.hashCode）；sourceKeyOf 认不出这一形态。
      final barePrefixed =
          ComicSourceTypeRegistry.jsPrefixedSourceKeyForBareHash(typeKey);
      if (barePrefixed != null &&
          (jsSourceRecordFor(barePrefixed) != null ||
              ComicSource.find(barePrefixed) != null)) {
        return barePrefixed;
      }
      // ① 未归一的 JS 源 type 形态（custom_js_<key> / custom_<key> 哈希）。
      final raw = ComicSourceTypeRegistry.sourceKeyOf(
          SourceTypeDomain.favorite, typeKey);
      if (raw != null) {
        final jsKey = jsKeyOfSourceKey(raw) ?? raw;
        final prefixed = jsSourceKeyOf(jsKey);
        if (jsSourceRecordFor(prefixed) != null ||
            ComicSource.find(prefixed) != null) {
          return prefixed;
        }
      }
      return null;
  }
}

/// 该来源是否支持"更新卡片信息"。
bool supportsFavoriteInfoUpdate(int typeKey) =>
    favoriteSourceKeyForType(typeKey) != null;

/// 内置 NHentai 收藏更新失败时，可改用的同站 JS 源 key；没有可用 JS 源时 null。
///
/// 用户 2026-12-26 真机：内置 NH 未登录 → `https://nhentai.net/g/<id>/` 被
/// Cloudflare challenge 拦下（403）；同一时间已登录的 JS 源 nhentai 的
/// API 200。因此只在内置 `nhentai`（type 6）的详情取数**失败之后**，且同站
/// JS 源 `custom_js_nhentai` **已安装并启用**时，才改走 JS 源取详情：
/// - 内置成功 → 仍走内置，绝不改道（用户拍板：内置能用仍走内置）；
/// - 只认 `nhentai` 站点，不扩散到其它源；
/// - JS 源已停用 / 未安装 → null（不降级，按原失败文案处理）；
/// - 不要求 JS 源一定「已登录」：是否必须登录由 JS 源自己的运行时决定，
///   `runtime.detail` 失败照常计入更新失败；这里只给出「已装 + 启用」候选。
///
/// 注册表尚未装配到该源（运行早期 / 单测只塞安装索引）时按已装记录判定。
String? nhentaiBuiltInUpdateFallbackSourceKey() {
  final jsSourceKey = jsSourceKeyOf('nhentai'); // custom_js_nhentai
  if (jsSourceKey.isEmpty) return null;
  final source = ComicSource.find(jsSourceKey);
  if (source != null) return source.isEnabled ? jsSourceKey : null;
  return jsSourceRecordFor(jsSourceKey) != null ? jsSourceKey : null;
}

/// 清洗要写回本地的标签：去空白、去空项、**过滤纯数字项**、去重（保持原顺序）。
///
/// 纯数字项来自各源接口里的分类 id（JM 列表接口的 `tags` 字段就混着 id），
/// 写进卡片只会显示成一串无意义数字。去重是因为 JM 的 category 与 category_sub
/// 可能是同一个标题（`parseJmListTags` 内部已经去过一次，这里再兜一层，
/// 防止其它源或后续改动引入重复）。
List<String> sanitizeFavoriteTags(Iterable<String> tags) {
  final result = <String>[];
  for (final raw in tags) {
    final tag = raw.trim();
    if (tag.isEmpty) continue;
    if (int.tryParse(tag) != null) continue;
    if (result.contains(tag)) continue;
    result.add(tag);
  }
  return result;
}

/// 由统一详情 DTO 构造 JS「更新信息」patch：与旧 `runtime.detail` 分支同口径。
///
/// - `name` = `title`（DTO 已把空白归一为 null、非空原样）；
/// - `author` = `(uploader ?? subTitle).trim()`，空 → null（重新按该表达式计算，
///   不取 DTO.author，确保与旧 JS 分支及缓存写入映射同口径）；
/// - `tags` = [sanitizeFavoriteTags] 后为空 → null 保留原值；
/// - `coverPath` = `coverPath`（DTO 已把空白归一为 null、非空原样）。
FavoriteInfoPatch _favoriteInfoPatchFromCachedJsDetail(OnlineDetailInfo info) {
  final author = (info.uploader ?? info.subTitle)?.trim() ?? '';
  final cleanedTags = sanitizeFavoriteTags(info.tags);
  return FavoriteInfoPatch(
    name: info.title,
    author: author.isEmpty ? null : author,
    tags: cleanedTags.isEmpty ? null : cleanedTags,
    coverPath: info.coverPath,
  );
}

/// 逐条更新收藏条目信息（名称 / 作者 / 标签 / 封面）。
///
/// [explicitComics] 为空时更新 [folder] 内的全部条目（操作区入口）；
/// 传入条目列表时只更新这几条（长按多选后的入口）。两种入口共用同一套逻辑。
///
/// 语义与边界：
/// - **串行执行**，每条之间让出事件循环，避免批量请求把界面卡住；
/// - 单条失败只跳过该条，不打断整批；
/// - 标签一律取**详情全量**（2026-12-19 用户拍板：「更新信息」也同步改全量）：
///   JS 用 `JsComicDetail.tags`；内置 6 源走统一详情入口 [fetchOnlineDetailInfo]
///   （一次请求拿全 title/author/coverPath/tags，2026-12-20 120 §13 方案 B；
///   不再用 `FavoriteInfoPatch.tags` 的列表口径；后者只服务既有契约）。
///   拿不到 / 清洗为空 → 传 null 保留原值；
/// - 取消后已更新的条目保留，剩余条目不再处理；
/// - 每条写入**必须 await 持久完成**后才计入 `updated`，失败如实计入 `failed`；
/// - 记录存在但库内已与详情一致 → 计 `unchanged`（「已是最新」= 幂等成功，**不算
///   失败**）；只有真正找不到 `(target, type)` 记录的 `notFound` 才计入 `failed`
///   并给「本地记录未找到」（89 §15 T8 修复真机「已更新 0 条，2 条更新失败」误报）；
/// - 全部结束后经 `LocalFavoritesManager` 的文件夹流通知列表重载。
///
/// 请求数（120 §13）：
/// - 内置 6 源生产路径：**1 次**详情请求（[fetchOnlineDetailInfo] 一次拿全 DTO，
///   由 DTO 的 title/author/coverPath/tags 全量写回）；此前是 `loadComicInfo` +
///   `fetchOnlineDetailTags` 两次。若 TTL 5 分钟内命中统一缓存（下载准备写缓存 /
///   上一次更新写入）→ 0 次。`loadComicInfo` 只用来判「该源是否支持更新信息」，
///   **不再调用**；失败文案统一「作品详情获取失败」。
/// - JS 源：先 [peekOnlineDetailInfo] 只读统一缓存（不取数）；命中 → 0 次
///   acquire / `runtime.detail`，直接用缓存 DTO 按旧 JS 口径写回；未命中 → 1 次
///   `runtime.detail`，成功后把详情写入统一详情缓存（之后收藏补全 / 再次更新在
///   TTL 内命中 0 次，120 §13 G4-S1）。
///
/// [onlineDetailTagsFetcher] 是 **120 测试兼容分支** 的注入：仅当测试显式传入时，
/// 内置分支走旧 `loadComicInfo + fetchOnlineDetailTags` 原逻辑（保持旧测试断言与
/// 旧语义）；**生产调用方永不传它**。JS 分支不经它（照旧用 `runtime.detail`）。
///
/// [onlineDetailInfoFetcher] 是新生产路径的测试注入：只替换统一入口的「每源网络
/// 取数」（走缓存 / 单飞 / 默认分派）；生产传 null。**不新增 `now` 参数**：
/// TTL 假时钟只在 `online_detail_info_test.dart` 验证。
///
/// 自动更新记录（124 §124.21）：每条 `updated` / `unchanged` 成功时同时调用
/// [markLocalFavoriteAutoUpdateSucceeded] 写自动更新的「成功记录」。手动「更新
/// 信息」与导入后进度页的更新阶段都不经过自动队列，不写的话滚动收藏夹时自动
/// 队列会把刚更新完的条目当「从未更新过」重新入队、再拉一遍详情。失败 /
/// notFound / 取消不写成功记录（原记录保持不动）。
Future<LocalFavoriteUpdateReport> updateLocalFavoritesCardInfo(
  String folder, {
  Iterable<FavoriteItem>? explicitComics,
  void Function(int completed, int total)? onProgress,
  bool Function()? isCancelled,
  OnlineDetailTagsFetcher? onlineDetailTagsFetcher,
  OnlineDetailInfoFetcher? onlineDetailInfoFetcher,
  bool notifyFoldersChanged = true,
}) async {
  final manager = LocalFavoritesManager();
  // 取副本：更新过程中会写库，不要让遍历依赖于正在变化的列表。
  final comics = List<FavoriteItem>.of(
    explicitComics ?? manager.getAllComics(folder),
  );
  final total = comics.length;
  var updated = 0;
  var unchanged = 0;
  var unsupported = 0;
  var failed = 0;
  var cancelled = false;
  String? firstError;
  var completed = 0;
  var anyPersisted = false;

  // 成功口径与自动队列一致：updated / unchanged 都写成功记录；失败 / notFound /
  // 取消不写。写记录失败只记日志，不影响更新结果（见 mark 函数注释）。
  Future<void> noteAutoUpdateSucceeded(FavoriteItem comic) =>
      markLocalFavoriteAutoUpdateSucceeded(folder: folder, comic: comic);

  onProgress?.call(0, total);

  for (final comic in comics) {
    if (isCancelled?.call() ?? false) {
      cancelled = true;
      break;
    }
    final sourceKey = favoriteSourceKeyForType(comic.type.key);
    if (sourceKey != null && isJsSourceKey(sourceKey)) {
      // JS 源：先只读统一详情缓存（不取数）；命中则不 acquire / 不调详情，直接用
      // 缓存 DTO 按旧 `runtime.detail` 分支同口径写回（120 §13 G4-S1）。未命中
      // 才走运行时详情；不要求源具备 `favoriteData`（那只给有登录能力的源，且
      // 「更新信息」不该依赖登录能力）。
      try {
        final cached = peekOnlineDetailInfo(
          sourceKey: sourceKey,
          target: comic.target,
        );
        FavoriteInfoPatch? patch;
        if (cached != null) {
          patch = _favoriteInfoPatchFromCachedJsDetail(cached);
        } else {
          final jsKey = jsKeyOfSourceKey(sourceKey)!;
          final outcome = await acquireJsRuntime(jsKey);
          final runtime = outcome.runtimeOrNull;
          if (runtime == null) {
            // 运行时不可用（未装/源文件缺失/建引擎失败）：计入失败并给出可读原因。
            failed++;
            firstError ??= jsRuntimeFailureMessage(outcome);
          } else {
            final comicId = JsComicIdentity.comicIdOfTarget(comic.target);
            final detail = await runtime.detail(comicId);
            if (detail == null) {
              // 源没有实现 comic.loadInfo：没有可更新信息的能力。
              unsupported++;
            } else {
              // 120 §13：更新信息拿到的详情写入统一详情缓存（TTL 5 分钟）→ 随后
              // 「收藏到本地」后台补全 / 再次更新（含 JS）命中 0 次请求。
              // 写缓存失败只记日志、不影响更新结果。
              try {
                putOnlineDetailInfo(
                  onlineDetailInfoFromJs(
                    detail,
                    sourceKey: sourceKey,
                    target: comic.target,
                  ),
                );
              } catch (error) {
                LogManager.addLog(
                  LogLevel.warning,
                  'LocalFavoriteUpdate',
                  '写详情缓存失败：$error',
                );
              }
              final author = (detail.uploader ?? detail.subTitle).trim();
              // 120 号计划：tags 改用详情全量（用户拍板「更新信息」同步改全量），
              // 原「详情全量标签会稀释本地搜索」的取舍已不成立。仍保留
              // `sanitizeFavoriteTags`（去空白/纯数字/去重）；清洗为空 → null
              // 保留原值，与内置分支同口径。
              final cleanedTags = sanitizeFavoriteTags(detail.tags);
              patch = FavoriteInfoPatch(
                name: detail.title.trim().isEmpty ? null : detail.title,
                author: author.isEmpty ? null : author,
                tags: cleanedTags.isEmpty ? null : cleanedTags,
                coverPath: detail.cover.trim().isEmpty ? null : detail.cover,
              );
            }
          }
        }
        if (patch != null) {
          if (patch.isEmpty) {
            unsupported++;
          } else {
            final outcome = await manager.updateComicInfoOutcome(
              folder,
              comic.target,
              comic.type.key,
              name: patch.name,
              author: patch.author,
              tags: patch.tags,
              coverPath: patch.coverPath,
            );
            switch (outcome) {
              case LocalFavoriteComicInfoUpdateOutcome.updated:
                updated++;
                anyPersisted = true;
                await syncVeneraMatchAfterFavoriteInfoUpdate(
                  folder: folder,
                  comic: comic,
                  detailSourceKey: sourceKey,
                  updated: true,
                );
                await noteAutoUpdateSucceeded(comic);
              case LocalFavoriteComicInfoUpdateOutcome.unchanged:
                // 无变化是幂等成功（「已是最新」），不能算失败。89 §15 T8。
                unchanged++;
                await syncVeneraMatchAfterFavoriteInfoUpdate(
                  folder: folder,
                  comic: comic,
                  detailSourceKey: sourceKey,
                  updated: false,
                );
                await noteAutoUpdateSucceeded(comic);
              case LocalFavoriteComicInfoUpdateOutcome.notFound:
                failed++;
                firstError ??= '本地记录未找到';
            }
          }
        }
      } catch (e, s) {
        failed++;
        firstError ??= e.toString();
        LogManager.addLog(
          LogLevel.error,
          'LocalFavoriteUpdate',
          'update ${comic.type.key}/${comic.target} failed: $e\n$s',
        );
      }
    } else {
      final loader = sourceKey == null
          ? null
          : ComicSource.find(sourceKey)?.favoriteData?.loadComicInfo;
      if (loader == null) {
        unsupported++;
      } else if (onlineDetailTagsFetcher != null) {
        // 120 测试兼容分支：仅当显式传入 `onlineDetailTagsFetcher` 时走旧的
        // `loadComicInfo + fetchOnlineDetailTags` 两次请求逻辑（旧断言/旧语义
        // 原样保留）。生产调用方永不传它，见函数文档。
        try {
          final res = await loader(comic.target);
          if (res.error) {
            failed++;
            firstError ??= res.errorMessageWithoutNull;
          } else {
            final patch = res.data;
            if (patch.isEmpty) {
              // 网络成功但没有任何可写字段：不算失败，也不写库（避免空更新）。
              unsupported++;
            } else {
              // 120 号计划：tags 改用详情全量（不再写 `patch.tags` 的列表口径）。
              // 详情失败 / 空 / 清洗为空 → null 保留原值；其余字段照旧来自
              // `loadComicInfo`。loader 非空才走到这里，sourceKey 必非空。
              final detailTags = await fetchOnlineDetailTags(
                sourceKey: sourceKey!,
                target: comic.target,
                fetcher: onlineDetailTagsFetcher,
              );
              final cleanedTags =
                  detailTags == null ? null : sanitizeFavoriteTags(detailTags);
              final tagsToWrite =
                  (cleanedTags == null || cleanedTags.isEmpty)
                      ? null
                      : cleanedTags;
              if (patch.name == null &&
                  patch.author == null &&
                  patch.coverPath == null &&
                  tagsToWrite == null) {
                // patch 只带列表口径 tags（本轮不写）+ 详情 tags 也没拿到：
                // 没有任何可写字段，与 patch.isEmpty 同口径计 unsupported。
                unsupported++;
              } else {
                // await：write 的 Future 才是"已持久化"的证据；不 await 会把排队
                // 当成已更新，用户在重启后看不到新信息却已收到"已更新 N 条"。
                final outcome = await manager.updateComicInfoOutcome(
                  folder,
                  comic.target,
                  comic.type.key,
                  name: patch.name,
                  author: patch.author,
                  tags: tagsToWrite,
                  coverPath: patch.coverPath,
                );
                switch (outcome) {
                  case LocalFavoriteComicInfoUpdateOutcome.updated:
                    updated++;
                    anyPersisted = true;
                    await syncVeneraMatchAfterFavoriteInfoUpdate(
                      folder: folder,
                      comic: comic,
                      detailSourceKey: sourceKey,
                      updated: true,
                    );
                    await noteAutoUpdateSucceeded(comic);
                  case LocalFavoriteComicInfoUpdateOutcome.unchanged:
                    unchanged++;
                    await syncVeneraMatchAfterFavoriteInfoUpdate(
                      folder: folder,
                      comic: comic,
                      detailSourceKey: sourceKey,
                      updated: false,
                    );
                    await noteAutoUpdateSucceeded(comic);
                  case LocalFavoriteComicInfoUpdateOutcome.notFound:
                    failed++;
                    firstError ??= '本地记录未找到';
                }
              }
            }
          }
        } catch (e, s) {
          failed++;
          firstError ??= e.toString();
          LogManager.addLog(
            LogLevel.error,
            'LocalFavoriteUpdate',
            'update ${comic.type.key}/${comic.target} failed: $e\n$s',
          );
        }
      } else {
        // 生产新路径（120 §13 方案 B）：一次 [fetchOnlineDetailInfo] 拿全 DTO
        // （走统一入口：缓存 / 单飞 / 默认分派 / 15 秒超时），name/author/
        // coverPath/tags 全来自这一份详情。`loader` 在上方只用于判支持，不调用。
        try {
          var info = await fetchOnlineDetailInfo(
            sourceKey: sourceKey!,
            target: comic.target,
            infoFetcher: onlineDetailInfoFetcher,
          );
          // 124 §124.12：内置 NHentai 取详情失败（用户 2026-12-26 真机：内置 NH
          // 未登录 → CF challenge 403）且同站 JS 源 nhentai 已安装并启用 →
          // 用 JS 源再取一次。只有「内置失败 + JS 可用」才改道：内置成功时
          // 原样写回（仍走内置）；其它源不降级。
          if (info == null && sourceKey == 'nhentai') {
            final jsSourceKey = nhentaiBuiltInUpdateFallbackSourceKey();
            // 收藏 target 是 `nhentai<id>` / 纯数字；JS 源要的是纯数字作品 id。
            final numericId = extractNhentaiNumericId(comic.target);
            if (jsSourceKey != null && numericId != null) {
              LogManager.addLog(
                LogLevel.info,
                'LocalFavoriteUpdate',
                '内置 nhentai 详情失败，改用同站 JS 源 $jsSourceKey（target=$numericId）',
              );
              info = await fetchOnlineDetailInfo(
                sourceKey: jsSourceKey,
                target: numericId,
                infoFetcher: onlineDetailInfoFetcher,
              );
            }
          }
          if (info == null) {
            // 唯一一次详情请求失败（含非法 target：统一入口不发请求直接 null）。
            failed++;
            firstError ??= '作品详情获取失败';
          } else {
            // 详情成功：tags 仍经 sanitizeFavoriteTags（去空白/纯数字/去重）；
            // 空 tags → null 保留原值（空 tags DTO 不算失败，其它字段照写）。
            final cleanedTags = sanitizeFavoriteTags(info.tags);
            final tagsToWrite = cleanedTags.isEmpty ? null : cleanedTags;
            final hasWritable = (info.title?.trim().isNotEmpty ?? false) ||
                (info.author?.trim().isNotEmpty ?? false) ||
                (info.coverPath?.trim().isNotEmpty ?? false) ||
                tagsToWrite != null;
            if (!hasWritable) {
              // 详情成功但没有任何可写字段：与既有「无可写字段」同口径计 unsupported。
              unsupported++;
            } else {
              final outcome = await manager.updateComicInfoOutcome(
                folder,
                comic.target,
                comic.type.key,
                name: info.title,
                author: info.author,
                tags: tagsToWrite,
                coverPath: info.coverPath,
              );
              switch (outcome) {
                case LocalFavoriteComicInfoUpdateOutcome.updated:
                  updated++;
                  anyPersisted = true;
                  await syncVeneraMatchAfterFavoriteInfoUpdate(
                    folder: folder,
                    comic: comic,
                    // 实际取到详情的源：内置 NH 走同站 JS 兜底成功时是 JS 源。
                    detailSourceKey: info.sourceKey,
                    updated: true,
                  );
                  await noteAutoUpdateSucceeded(comic);
                case LocalFavoriteComicInfoUpdateOutcome.unchanged:
                  unchanged++;
                  await syncVeneraMatchAfterFavoriteInfoUpdate(
                    folder: folder,
                    comic: comic,
                    detailSourceKey: info.sourceKey,
                    updated: false,
                  );
                  await noteAutoUpdateSucceeded(comic);
                case LocalFavoriteComicInfoUpdateOutcome.notFound:
                  failed++;
                  firstError ??= '本地记录未找到';
              }
            }
          }
        } catch (e, s) {
          failed++;
          firstError ??= e.toString();
          LogManager.addLog(
            LogLevel.error,
            'LocalFavoriteUpdate',
            'update ${comic.type.key}/${comic.target} failed: $e\n$s',
          );
        }
      }
    }
    completed++;
    onProgress?.call(completed, total);
    // 让出事件循环：批量网络请求期间界面仍能响应取消与重绘。
    await Future<void>.delayed(Duration.zero);
  }

  // 124 §124.2：自动更新成功后由收藏页自行刷新夹内列表（`_contentVersion++`），
  // 不走 folders 流 —— 那条流会让收藏页 `_applyFolders` 清空用户正在进行的
  // 多选。手动更新（默认 true）保持原行为不变。
  if (anyPersisted && notifyFoldersChanged) {
    manager.notifyFoldersChanged();
  }

  return LocalFavoriteUpdateReport(
    total: total,
    updated: updated,
    unchanged: unchanged,
    unsupported: unsupported,
    failed: failed,
    cancelled: cancelled,
    firstErrorMessage: firstError,
  );
}

/// 收藏条目「更新信息」成功后，把匹配队列里同一收藏的待匹配行同步标成 matched
/// （124 §124.16 / §124.18）。
///
/// 触发点：本文件 [updateLocalFavoritesCardInfo] 的每条 `updated` / `unchanged`
/// 之后——手动「更新信息」、自动更新（[defaultLocalFavoriteAutoUpdateRunner]）
/// 与导入后进度页的「更新信息」阶段都走这条链路，所以只在这里挂一次就能全覆盖。
/// 收藏页自动更新成功分支会再调一次（幂等：真实链路在函数内已标过，第二次 0 行）。
///
/// 查找逐级放宽（[VeneraFavoriteUpdateMatchSync.syncAfterFavoriteUpdateDetailed]）：
/// folder+target+type 全等 → 忽略 folder 的 target+type → 仅 target，命中即止。
/// 日志（`LocalFavoriteUpdate`，124 §124.18）：兼容层命中记 info（含层级 / 条数 /
/// folder / target / type）；真正未命中记 warning（含 folder / target / type 与本根
/// 待匹配 / 总行数）；精确命中、幂等 0（同 target 已 matched / ignored）、空根、异常
/// 不记（异常由 catch 处的 warning 覆盖），避免刷屏和把幂等补调误报成未命中。
///
/// 回放快照取**库里更新后的收藏条目**（比入参旧快照新）：name / author /
/// coverPath / tags 写进 [VeneraMatchMeta]；pageCount / uploader / subTitle 更新
/// 链路拿不到 → 留 null（回放白名单不覆盖 null，不会抹掉 download 行原值）。
/// `matchedComicId` 用收藏 target（任务书口径；EH 回放用 matchedTarget 写完整
/// 链接，其它源的下载记录 comicId 与收藏 target 同源）。
///
/// 边界：空暂存根（没导入过 venera）/ 没找到待匹配行 / 已 matched → false；
/// 任何异常只记日志返回 false，绝不影响「更新信息」本身的结果。
Future<bool> syncVeneraMatchAfterFavoriteInfoUpdate({
  required String folder,
  required FavoriteItem comic,
  String? detailSourceKey,
  bool updated = true,
}) async {
  final sourceKey =
      (detailSourceKey ?? favoriteSourceKeyForType(comic.type.key))?.trim() ?? '';
  if (sourceKey.isEmpty) return false;
  try {
    var latest = comic;
    try {
      for (final item in LocalFavoritesManager().getAllComics(folder)) {
        if (item.target == comic.target && item.type.key == comic.type.key) {
          latest = item;
          break;
        }
      }
    } catch (_) {
      // 读不到最新条目 → 用入参快照（自动更新入队时/这次更新前的那个）。
    }
    final target = latest.target.trim();
    if (target.isEmpty) return false;
    final meta = VeneraMatchMeta(
      title: _nonEmptyOrNull(latest.name),
      author: _nonEmptyOrNull(latest.author),
      cover: _nonEmptyOrNull(latest.coverPath),
      tags: sanitizeFavoriteTags(latest.tags),
      sourceName: sourceKey,
    );
    final sync = await VeneraFavoriteUpdateMatchSync()
        .syncAfterFavoriteUpdateDetailed(
      folder: folder,
      favoriteTarget: target,
      favoriteType: latest.type.key,
      matchedSourceKey: sourceKey,
      matchedTarget: onlineDetailCanonicalTarget(sourceKey, target) ?? target,
      matchedComicId: target,
      matchedMetaJson: meta.encode(),
      favoriteWriteState: updated
          ? VeneraFavoriteWriteState.updated
          : VeneraFavoriteWriteState.unchanged,
    );
    _logVeneraFavoriteUpdateSyncOutcome(
      folder: folder,
      target: target,
      typeKey: latest.type.key,
      result: sync,
    );
    return sync.matched;
  } catch (error) {
    LogManager.addLog(
      LogLevel.warning,
      'LocalFavoriteUpdate',
      '同步匹配队列已匹配失败（folder=$folder target=${comic.target} '
      'type=${comic.type.key}）：$error',
    );
    return false;
  }
}

/// 更新信息 → 匹配同步的日志（124 §124.18）。
///
/// - 兼容命中（忽略 folder 或 type）：info，带层级 / 条数 / folder / target / type；
/// - 真正未命中（有根、查库成功、0 行、同 target 也没有任何行）：warning，带
///   folder / target / type 与本根待匹配 / 总行数，供真机日志定位线索对不上；
/// - 精确命中 / 幂等 0（同 target 已 matched / ignored）/ 空根 / 异常：不记。
///
/// 幂等 0 不记是关键：自动更新链路在 `updateLocalFavoritesCardInfo` 内已标过，
/// 收藏页成功分支还会幂等补调一次（返回 0）；若按「0 行」一刀切记 warning，
/// 每次自动更新成功都会多一条误导性的「未命中」。
void _logVeneraFavoriteUpdateSyncOutcome({
  required String folder,
  required String target,
  required int typeKey,
  required VeneraFavoriteUpdateSyncResult result,
}) {
  final where = 'folder=$folder target=$target type=$typeKey';
  if (result.usedFallback) {
    final tierLabel = result.tier?.label ?? '兼容条件';
    LogManager.addLog(
      LogLevel.info,
      'LocalFavoriteUpdate',
      '同步匹配队列已匹配：$tierLabel ${result.marked} 条（$where）',
    );
    return;
  }
  if (result.isMiss) {
    final miss = result.match?.miss;
    LogManager.addLog(
      LogLevel.warning,
      'LocalFavoriteUpdate',
      '同步匹配队列未命中（$where）：本根待匹配 ${miss?.pendingRowsInRoot ?? 0} 条 / '
      '共 ${miss?.totalRowsInRoot ?? 0} 条，同 target ${miss?.sameTargetRows ?? 0} 条'
      '（favorite_target 与 target 对不上，或该行尚未建）',
    );
  }
}

String? _nonEmptyOrNull(String value) {
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

/// 结果摘要文案（供对话框与 SnackBar 共用，保证两处口径一致）。
///
/// 89 §15 T8：`unchanged`（无变化 = 已是最新）算成功，不再并入 failed；
/// `updated == 0 && unchanged > 0` 时以「N 条已是最新」开头，不出现「已更新 0 条」。
String buildLocalFavoriteUpdateSummary(LocalFavoriteUpdateReport report) {
  if (report.isEmpty) return '没有需要更新的条目';
  if (report.unsupported == report.total && report.updated == 0) {
    return '这 ${report.total} 条都不支持更新'
        '（支持内置六源与已安装的 JS 源）';
  }
  final parts = <String>[];
  if (report.updated > 0) {
    parts.add('已更新 ${report.updated} 条');
  }
  if (report.unchanged > 0) {
    parts.add('${report.unchanged} 条已是最新');
  }
  if (parts.isEmpty) {
    // 全部 failed（或取消前无任何结果）时保留「已更新 0 条」的旧口径。
    parts.add('已更新 ${report.updated} 条');
  }
  if (report.unsupported > 0) parts.add('${report.unsupported} 条来源不支持');
  if (report.failed > 0) parts.add('${report.failed} 条更新失败');
  if (report.cancelled) parts.add('已取消，剩余未处理');
  final summary = parts.join('，');
  final firstError = report.firstErrorMessage;
  return firstError == null ? summary : '$summary。原因示例：$firstError';
}
