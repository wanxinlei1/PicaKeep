/// 写库成功后「后台静默补全详情全量 tags」的 helper（120 §13.6.2）。
///
/// 时机（120 §13.6.3 三个调用点）：收藏面板 / 单条转存对话框**写库返回后**，在
/// `if (!mounted) return;` / `if (!parentCtx.mounted) return;` **之前** `unawaited`
/// 启动；不依赖 `BuildContext` / `State` / `mounted`，页面退出后仍继续完成。
///
/// 范围（D3）：只补 `added` + `alreadyPresent`（本次用户主动「收藏到本地」确认
/// 存在的写入关系）；`failed` 未写入、`targetFailures` 整夹失败无关系结果，均不补。
/// 不扫描全库（「旧数据不自动迁移」）。
///
/// 静默：不弹任何进度 / 失败提示；失败、空 tags、noChange 都只进日志计数；
/// 永不抛出（顶层 catch 吞掉，调用方 `unawaited(...)` 无需 catchError）。
library;

import 'online_detail_tags.dart';
import 'local_favorites.dart';
import 'log.dart';

/// 后台补全结果（日志 / 测试用；不驱动 UI 提示）。
class LocalFavoriteDetailTagBackfillReport {
  const LocalFavoriteDetailTagBackfillReport({
    required this.totalRelations,
    required this.targets,
    required this.fetched,
    required this.skippedNoDetail,
    required this.written,
    required this.unchanged,
    required this.failed,
  });

  /// 入参中 `added` + `alreadyPresent` 的关系数（去重前）。
  final int totalRelations;

  /// 去重后需要取详情的 target 数。
  final int targets;

  /// 取到非空详情 tags 的 target 数。
  final int fetched;

  /// 详情失败 / 空而跳过写入的关系数。
  final int skippedNoDetail;

  /// 批量 API 返回 changed 的关系数（实际写入库）。
  final int written;

  /// 库中已是同 tags / 记录不存在（`updateComicInfoWithoutNotification` 返回
  /// false = noChange，**不是失败**）。
  final int unchanged;

  /// 批量 API 单条写库异常数。
  final int failed;

  @override
  String toString() => 'LocalFavoriteDetailTagBackfillReport('
      'totalRelations: $totalRelations, targets: $targets, fetched: $fetched, '
      'skippedNoDetail: $skippedNoDetail, written: $written, '
      'unchanged: $unchanged, failed: $failed)';
}

/// 写库成功后后台静默补全详情全量 tags：不依赖 BuildContext / State / mounted；
/// 永不抛（顶层 catch 吞掉并日志）；不弹任何提示；串行取数、同 target 只取一次。
///
/// 实现要点：
/// 1. 入口先 `relations.toList(growable: false)`（入参可以是惰性 / 一次性可迭代，
///    只遍历一次；后续过滤 / 计数 / 分组都用这份固化的列表）；
/// 2. 只保留 `added` + `alreadyPresent`；按 `(folder, target.trim(), typeKey)`
///    去重，再按 `target.trim()`（首次出现顺序）分组；
/// 3. 每个 target 只取一次详情：`fetcher != null` → [fetchOnlineDetailTags] 直通
///    （120 页面测试注入，不读/写缓存）；否则 → [fetchOnlineDetailInfo] 取
///    `info?.tags`（统一入口：缓存 / 单飞 / 默认分派）。每取完一个 target 让出
///    一次事件循环（串行，同 enrich 先例）；
/// 4. tags 为 null / 空 → 该 target 名下关系计 `skippedNoDetail`，不写库
///    （空 tags 的 DTO 也算空：不误写空 tags）；不重试、不提示；
/// 5. tags 非空 → 给该 target 名下全部关系各生成一条 [LocalFavoriteTagUpdate]
///    （跨夹 / 跨 type 都写），**一次** [LocalFavoritesManager.backfillComicTags]
///    批量回写（一次 `_runStructural` + 仅 changed>0 时一次 `_emitAndSync`）；
///    `written/unchanged/failed` 直接来自批量 API 的统计；
/// 6. 任何异常（含入参迭代、取数、构造、写库）顶层捕获并记 warning 日志，返回
///    截至目前统计，**不外抛**。
Future<LocalFavoriteDetailTagBackfillReport> backfillLocalFavoriteDetailTags({
  required String sourceKey,
  required Iterable<LocalFavoriteRelationResult> relations,
  OnlineDetailTagsFetcher? fetcher,
  OnlineDetailInfoFetcher? infoFetcher,
}) async {
  var totalRelations = 0;
  var targets = 0;
  var fetched = 0;
  var skippedNoDetail = 0;
  var written = 0;
  var unchanged = 0;
  var failed = 0;
  try {
    // 入口固化：惰性 / 一次性可迭代只遍历这一次，后续全部基于 input。
    final input = relations.toList(growable: false);

    // 范围过滤（D3）：只补 added + alreadyPresent；failed 未写入、不补。
    final included = <LocalFavoriteRelationResult>[];
    for (final relation in input) {
      if (relation.status == LocalFavoriteAddStatus.added ||
          relation.status == LocalFavoriteAddStatus.alreadyPresent) {
        included.add(relation);
      }
    }
    totalRelations = included.length;

    // 去重（同夹同 target 同 type 只写一次）+ 按 target.trim() 分组（保持首次出现顺序）。
    final orderedTargets = <String>[];
    final groups = <String, List<LocalFavoriteRelationResult>>{};
    final seen = <String>{};
    for (final relation in included) {
      final target = relation.target.trim();
      final dedupeKey = '${relation.folder}\u0000$target\u0000${relation.type.key}';
      if (!seen.add(dedupeKey)) continue;
      final group = groups[target];
      if (group != null) {
        group.add(relation);
      } else {
        groups[target] = [relation];
        orderedTargets.add(target);
      }
    }
    targets = orderedTargets.length;

    // 串行取数：同一 target 只取一次详情；tags 非空时给名下全部关系生成 update。
    final updates = <LocalFavoriteTagUpdate>[];
    for (final target in orderedTargets) {
      final group = groups[target]!;
      List<String>? tags;
      if (fetcher != null) {
        tags = await fetchOnlineDetailTags(
          sourceKey: sourceKey,
          target: target,
          fetcher: fetcher,
        );
      } else {
        final info = await fetchOnlineDetailInfo(
          sourceKey: sourceKey,
          target: target,
          infoFetcher: infoFetcher,
        );
        tags = info?.tags;
      }
      if (tags == null || tags.isEmpty) {
        // 详情失败 / 空（含空 tags 的 DTO）：该 target 名下关系全部跳过，不写库。
        skippedNoDetail += group.length;
      } else {
        fetched++;
        for (final relation in group) {
          updates.add(LocalFavoriteTagUpdate(
            folder: relation.folder,
            target: relation.target,
            typeKey: relation.type.key,
            tags: tags,
          ));
        }
      }
      // 让出事件循环：串行取数期间其它后台任务 / UI 仍能推进（同 enrich 先例）。
      await Future<void>.delayed(Duration.zero);
    }

    if (updates.isNotEmpty) {
      final writeReport =
          await LocalFavoritesManager().backfillComicTags(updates);
      written = writeReport.changed;
      unchanged = writeReport.unchanged;
      failed = writeReport.failed;
    }

    LogManager.addLog(
      LogLevel.info,
      'OnlineDetailBackfill',
      '详情 tags 后台补全完成：totalRelations=$totalRelations, targets=$targets, '
      'fetched=$fetched, skippedNoDetail=$skippedNoDetail, written=$written, '
      'unchanged=$unchanged, failed=$failed',
    );
  } catch (e, s) {
    // 永不外抛：写库已成功（列表 tags 已落库），补全失败只记日志。
    LogManager.addLog(
      LogLevel.warning,
      'OnlineDetailBackfill',
      '详情 tags 后台补全异常：$e\n$s',
    );
  }
  return LocalFavoriteDetailTagBackfillReport(
    totalRelations: totalRelations,
    targets: targets,
    fetched: fetched,
    skippedNoDetail: skippedNoDetail,
    written: written,
    unchanged: unchanged,
    failed: failed,
  );
}
