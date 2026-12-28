import 'package:flutter/material.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/runtime_ops.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_enqueue_receipt.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/network/base_comic.dart' show BaseComic, CustomComic;
import 'package:picakeep/network/res.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart'
    show EhNetwork;
import 'package:picakeep/network/eh_network/eh_models.dart' show Gallery;
import 'package:picakeep/network/jm_network/jm_network.dart' show JmNetwork;
import 'package:picakeep/network/komiic_network/komiic_network.dart'
    show KomiicNetwork;
import 'package:picakeep/network/nhentai_network/models.dart' show NhentaiComic;
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart'
    show NhentaiNetwork;
import 'package:picakeep/network/picacg_network/picacg_network.dart'
    show PicacgNetwork;
import 'package:picakeep/network/pixiv_network/pixiv_network.dart'
    show PixivNetwork;
import 'package:picakeep/pages/online_comic/chapter_download_selection.dart'
    show showOnlineChapterDownloadSelectionDeferred;
import 'package:picakeep/pages/online_comic/download_feedback.dart'
    show showDownloadEnqueueFeedback;

/// Optional page seam for tests that do not issue source requests.
typedef OnlineBatchDownloadPlanBuilder = Future<BatchDownloadPlan?> Function(
  ComicSource source,
  BaseComic comic,
  String key,
  bool Function() isCurrent,
);

/// Compatibility seam for callers that still resolve and choose immediately.
typedef OnlineBatchDownloadEntryBuilder = Future<BatchDownloadEntry?> Function(
  BuildContext context,
  ComicSource source,
  BaseComic comic,
  String key,
);

/// 下载准备成功后把已取到的完整详情写入统一详情缓存（122 §4.6 / 120 §13.6.4）。
///
/// 只在 prepare 成功拿到 plan 之后调用：写缓存绝不改变下载准备结果/错误路径；
/// 任何异常（含映射构造）只记日志吞掉；空 tags / 规范化失败由
/// [putOnlineComicDetail] 返回 false（不缓存）。同步内存操作，不新增 await / 请求。
///
/// 122 起写入的是**完整详情**缓存（`complete: true`）：随后收藏补全 / 更新信息经
/// `fetchOnlineDetailInfo` / `peekOnlineDetailInfo` 命中同一份投影（120 §13）。
/// 映射 `target` 一律传点击条目的 `comic.id`（120 §13 G4-S2：不用详情返回的
/// `detail.id` / `detail.link`）——与「收藏到本地」写库/「更新信息」使用的
/// target 同口径，随后后台补全 / 更新信息才能命中同一缓存 key。
void _cachePreparedOnlineDetail(OnlineComicDetail Function() build) {
  try {
    final detail = build();
    if (detail.tags.isEmpty) return;
    putOnlineComicDetail(detail);
  } catch (error) {
    // 写缓存绝不改变下载准备结果：失败只记日志吞掉。
    LogManager.addLog(
      LogLevel.warning,
      'OnlineDetailInfo',
      '下载准备写详情缓存失败：$error',
    );
  }
}

/// Loads only the selected work's details. Chapter status scans and the chapter
/// picker are deferred until the user's explicit Download action.
Future<BatchDownloadPlan?> prepareOnlineBatchDownloadPlan({
  required ComicSource source,
  required BaseComic comic,
  required String key,
  required bool Function() isCurrent,
  OnlineDownloadManager? downloadManager,
  @visibleForTesting
  Future<JsRuntimeOutcome> Function(String jsKey)? jsRuntimeAcquirer,
}) async {
  final sourceGeneration = source.onlineGeneration;
  final account = source.data['token'];
  bool sourceIsCurrent() =>
      identical(ComicSource.find(source.key), source) &&
      source.onlineGeneration == sourceGeneration &&
      source.isEnabled &&
      (!source.requiresLogin || source.isLoggedIn) &&
      source.data['token'] == account;

  void checkCurrent() {
    if (!isCurrent()) return;
    if (!sourceIsCurrent()) {
      throw StateError('账号或来源已改变，请重新选择');
    }
  }

  if (isJsSourceKey(source.key)) {
    return _prepareJsBatchDownloadPlan(
      source: source,
      comic: comic,
      key: key,
      isCurrent: isCurrent,
      sourceIsCurrent: sourceIsCurrent,
      checkCurrent: checkCurrent,
      downloadManager: downloadManager,
      jsRuntimeAcquirer: jsRuntimeAcquirer,
    );
  }

  switch (source.key.toLowerCase()) {
    case 'picacg':
      final result = await PicacgNetwork().getComicInfo(comic.id);
      checkCurrent();
      if (!isCurrent()) return null;
      if (result.error) throw StateError(result.errorMessageWithoutNull);
      final detail = result.data;
      final plan = _chapterPlan(
        key: key,
        title: detail.title,
        sourceKey: source.key,
        chapterNames: detail.eps,
        candidateIds: <String>[detail.id, 'picacg${detail.id}'],
        sourceIsCurrent: sourceIsCurrent,
        enqueue: (indexes) => OnlineDownloadManager.instance
            .enqueuePicacg(detail, chapterIndexes: indexes),
      );
      _cachePreparedOnlineDetail(
          () => onlineComicDetailFromPicacg(detail, target: comic.id));
      return plan;
    case 'jm':
      final result = await JmNetwork().getComicInfo(comic.id);
      checkCurrent();
      if (!isCurrent()) return null;
      if (result.error) throw StateError(result.errorMessageWithoutNull);
      final detail = result.data;
      final chapters = List<String>.generate(
        detail.series.length,
        (index) => index < detail.epNames.length
            ? detail.epNames[index]
            : '第${index + 1}章',
      );
      final plan = _chapterPlan(
        key: key,
        title: detail.title,
        sourceKey: source.key,
        chapterNames: chapters,
        candidateIds: <String>['jm${detail.id}'],
        sourceIsCurrent: sourceIsCurrent,
        enqueue: (indexes) => OnlineDownloadManager.instance
            .enqueueJm(detail, chapterIndexes: indexes),
      );
      _cachePreparedOnlineDetail(
          () => onlineComicDetailFromJm(detail, target: comic.id));
      return plan;
    case 'komiic':
      final result = await KomiicNetwork().getComicInfo(comic.id);
      checkCurrent();
      if (!isCurrent()) return null;
      if (result.error) throw StateError(result.errorMessageWithoutNull);
      final detail = result.data;
      final plan = _chapterPlan(
        key: key,
        title: detail.title,
        sourceKey: source.key,
        chapterNames: detail.chapters
            .map((chapter) => chapter.displayName)
            .toList(growable: false),
        candidateIds: <String>['komiic${detail.id}'],
        sourceIsCurrent: sourceIsCurrent,
        enqueue: (indexes) => OnlineDownloadManager.instance
            .enqueueKomiic(detail, chapterIndexes: indexes),
      );
      _cachePreparedOnlineDetail(
          () => onlineComicDetailFromKomiic(detail, target: comic.id));
      return plan;
    case 'ehentai':
      final result = await EhNetwork().getGalleryInfo(comic.id);
      checkCurrent();
      if (!isCurrent()) return null;
      if (result.error) throw StateError(result.errorMessageWithoutNull);
      final Gallery detail = result.data;
      final plan = _singleWorkPlan(
        key: key,
        title: detail.title,
        sourceIsCurrent: sourceIsCurrent,
        enqueue: () =>
            OnlineDownloadManager.instance.enqueueEhentaiForBatch(detail),
      );
      _cachePreparedOnlineDetail(
          () => onlineComicDetailFromEh(detail, target: comic.id));
      return plan;
    case 'nhentai':
      final result = await NhentaiNetwork().getComicInfo(comic.id);
      checkCurrent();
      if (!isCurrent()) return null;
      if (result.error) throw StateError(result.errorMessageWithoutNull);
      final NhentaiComic detail = result.data;
      final plan = _singleWorkPlan(
        key: key,
        title: detail.title,
        sourceIsCurrent: sourceIsCurrent,
        enqueue: () =>
            OnlineDownloadManager.instance.enqueueNhentaiForBatch(detail),
      );
      _cachePreparedOnlineDetail(
          () => onlineComicDetailFromNhentai(detail, target: comic.id));
      return plan;
    case 'pixiv':
      final result = await PixivNetwork().getComicInfo(comic.id);
      checkCurrent();
      if (!isCurrent()) return null;
      if (result.error) throw StateError(result.errorMessageWithoutNull);
      final detail = result.data;
      final plan = _singleWorkPlan(
        key: key,
        title: detail.title,
        sourceIsCurrent: sourceIsCurrent,
        enqueue: () =>
            OnlineDownloadManager.instance.enqueuePixivForBatch(detail),
      );
      _cachePreparedOnlineDetail(
          () => onlineComicDetailFromPixiv(detail, target: comic.id));
      return plan;
    default:
      final runtime = DeclarativeSources.runtimes[source.key];
      if (runtime == null || comic is! CustomComic) {
        throw UnsupportedError('该来源暂不支持批量下载');
      }
      final detail = await runtime.detail(comic.id);
      checkCurrent();
      if (!isCurrent()) return null;
      return _chapterPlan(
        key: key,
        title: detail.title,
        sourceKey: source.key,
        chapterNames: detail.chapters.values.toList(growable: false),
        candidateIds: <String>[runtime.downloadId(detail.id)],
        sourceIsCurrent: sourceIsCurrent,
        enqueue: (indexes) => OnlineDownloadManager.instance
            .enqueueDeclarative(runtime, detail, chapterIndexes: indexes),
      );
  }
}

class _JsBatchDownloadError implements Exception {
  const _JsBatchDownloadError(this.message);

  final String message;

  @override
  String toString() => message;
}

final Map<String, Future<JsRuntimeOutcome>> _jsRuntimeAcquires = {};

/// 合并同一 jsKey 正在进行的 acquire：`JsSources.runtimeFor` 无并发保护
/// （js_source/sources.dart:523-568），多选准备并发 2
/// （batch_download_session.dart:114）。
///
/// 只合并进行中的 acquire；完成（含失败）即移除，重选可重试；不同 jsKey 互不
/// 影响。[acquire] 生产传 `acquireJsRuntime`；测试传 `jsRuntimeAcquirer`（计数/
/// 门闸/失败序列）——只有经这个 seam 才能观测到「并发同 key 只调用一次」。
Future<JsRuntimeOutcome> _acquireJsRuntimeForBatch(
  String jsKey,
  Future<JsRuntimeOutcome> Function(String jsKey) acquire,
) {
  final pending = _jsRuntimeAcquires[jsKey];
  if (pending != null) return pending;
  final future = acquire(jsKey);
  _jsRuntimeAcquires[jsKey] = future;
  // 用独立的吞错观察者做清理：失败由调用方（prepare）处理，清理本身不能再派生
  // 一个无人监听的失败 Future，否则会变成未处理的异步异常。
  future.then<void>((_) {}, onError: (Object _, StackTrace __) {}).whenComplete(() {
    if (identical(_jsRuntimeAcquires[jsKey], future)) {
      _jsRuntimeAcquires.remove(jsKey);
    }
  });
  return future;
}

/// JS 源（`custom_js_<jsKey>`）的批量下载计划：读一次详情，再复用 `_chapterPlan`
/// 的延迟选章、已下载/排队过滤与入队契约。
///
/// 校验顺序不可调换（见 116 号计划 §6.5/§6.8）：
/// acquire → `isCurrent` 早退 → `!source.isEnabled`（停用专用文案）→ 运行时结局
/// → `jsSourceDownloadBlockedReason`（未安装/停用/缺 loadEp/引擎已释放）→
/// `checkCurrent` → `detail`。停用/缺 loadEp/引擎已释放必须在 `detail` 之前判，
/// 否则 `checkCurrent` 的通用 StateError 或 `detail` 首行的 `hasPath`（不在 try 里）
/// 会抢走专用文案，并先发一次 `comic.loadInfo` 请求。
Future<BatchDownloadPlan?> _prepareJsBatchDownloadPlan({
  required ComicSource source,
  required BaseComic comic,
  required String key,
  required bool Function() isCurrent,
  required bool Function() sourceIsCurrent,
  required void Function() checkCurrent,
  OnlineDownloadManager? downloadManager,
  Future<JsRuntimeOutcome> Function(String jsKey)? jsRuntimeAcquirer,
}) async {
  if (comic is! CustomComic) {
    throw const _JsBatchDownloadError('该来源暂不支持批量下载');
  }
  final jsKey = jsKeyOfSourceKey(source.key)!;
  final outcome = await _acquireJsRuntimeForBatch(
      jsKey, jsRuntimeAcquirer ?? acquireJsRuntime);
  if (!isCurrent()) return null;
  if (!source.isEnabled) {
    throw const _JsBatchDownloadError('JS 源已停用，请先在来源设置里启用');
  }
  if (outcome is! JsRuntimeReady) {
    throw _JsBatchDownloadError(jsRuntimeFailureMessage(outcome));
  }
  final runtime = outcome.runtime;
  final blocked = OnlineDownloadManager.jsSourceDownloadBlockedReason(runtime);
  if (blocked != null) throw _JsBatchDownloadError(blocked);
  checkCurrent();
  if (!isCurrent()) return null;
  final detail = await runtime.detail(comic.id);
  checkCurrent();
  if (!isCurrent()) return null;
  if (detail == null) {
    throw const _JsBatchDownloadError(
        '该源未提供作品详情接口（comic.loadInfo），无法读取作品信息');
  }
  if (detail.id.trim().isEmpty) {
    throw const _JsBatchDownloadError('该源返回的作品标识为空');
  }
  final title = detail.title.trim().isNotEmpty ? detail.title : comic.title;
  final manager = downloadManager ?? OnlineDownloadManager.instance;
  final plan = _chapterPlan(
    key: key,
    title: title,
    sourceKey: source.key,
    chapterNames: OnlineDownloadManager.jsDownloadChapterNames(detail),
    candidateIds: <String>[
      OnlineDownloadManager.jsDownloadId(source.key, detail.id),
    ],
    sourceIsCurrent: sourceIsCurrent,
    enqueue: (indexes) =>
        manager.enqueueJsSource(runtime, detail, chapterIndexes: indexes),
    downloadManager: downloadManager,
  );
  _cachePreparedOnlineDetail(() => onlineComicDetailFromJs(detail,
      sourceKey: source.key, target: comic.id));
  return plan;
}

/// Adapts a pre-resolved entry used by page tests to the deferred session API.
BatchDownloadPlan readyBatchDownloadPlan(BatchDownloadEntry entry) =>
    BatchDownloadPlan(
      key: entry.key,
      title: entry.title,
      selectForEnqueue: (context, isCurrent) async =>
          context.mounted && isCurrent() ? entry : null,
    );

/// Existing detail-page behavior remains available for legacy callers.
Future<BatchDownloadEntry?> resolveOnlineBatchDownloadEntry({
  required BuildContext context,
  required ComicSource source,
  required BaseComic comic,
  required String key,
  required bool Function() isCurrent,
}) async {
  final plan = await prepareOnlineBatchDownloadPlan(
    source: source,
    comic: comic,
    key: key,
    isCurrent: isCurrent,
  );
  if (plan == null || !context.mounted || !isCurrent()) return null;
  return plan.selectForEnqueue(context, isCurrent);
}

BatchDownloadPlan _singleWorkPlan({
  required String key,
  required String title,
  required bool Function() sourceIsCurrent,
  required Future<Res<bool>> Function() enqueue,
}) =>
    BatchDownloadPlan(
      key: key,
      title: title,
      selectForEnqueue: (context, isCurrent) async {
        if (!context.mounted || !isCurrent() || !sourceIsCurrent()) return null;
        return BatchDownloadEntry(key: key, title: title, enqueue: enqueue);
      },
    );

BatchDownloadPlan _chapterPlan({
  required String key,
  required String title,
  required String sourceKey,
  required List<String> chapterNames,
  required List<String> candidateIds,
  required bool Function() sourceIsCurrent,
  required Future<Res<bool>> Function(List<int> indexes) enqueue,
  OnlineDownloadManager? downloadManager,
}) {
  if (chapterNames.isEmpty) {
    throw StateError('该作品没有可下载的章节');
  }
  final chapters = List<String>.unmodifiable(chapterNames);
  final candidates = List<String>.unmodifiable(candidateIds);
  return BatchDownloadPlan(
    key: key,
    title: title,
    selectForEnqueue: (context, isCurrent) async {
      if (!context.mounted || !isCurrent() || !sourceIsCurrent()) return null;
      final manager = downloadManager ?? OnlineDownloadManager.instance;
      var managerVersion = manager.version.value;
      var localDataVersion = App.localDataVersion.value;
      var statuses = await manager.chapterStatuses(
        sourceKey: sourceKey,
        candidateIds: candidates,
        chapterCount: chapters.length,
      );
      if (!context.mounted || !isCurrent() || !sourceIsCurrent()) return null;
      if (manager.version.value != managerVersion ||
          App.localDataVersion.value != localDataVersion) {
        managerVersion = manager.version.value;
        localDataVersion = App.localDataVersion.value;
        statuses = await manager.chapterStatuses(
          sourceKey: sourceKey,
          candidateIds: candidates,
          chapterCount: chapters.length,
        );
        if (!context.mounted || !isCurrent() || !sourceIsCurrent()) return null;
      }
      bool initialStatusesAreCurrent() =>
          manager.version.value == managerVersion &&
          App.localDataVersion.value == localDataVersion;

      final available = List<int>.generate(chapters.length, (i) => i)
          .where((index) =>
              (statuses[index] ?? ChapterDownloadStatus.available) ==
              ChapterDownloadStatus.available)
          .toList(growable: false);
      if (available.isEmpty) {
        if (statuses.values.contains(ChapterDownloadStatus.failed)) {
          showOperationFeedback(
            context,
            '当前没有可加入队列的章节',
            kind: OperationFeedbackKind.download,
            status: OperationFeedbackStatus.existing,
          );
        } else {
          showDownloadEnqueueFeedback(
            context,
            const Res<bool>(
              true,
              subData: DownloadEnqueueReceipt(DownloadEnqueueStatus.existing),
            ),
          );
        }
        return null;
      }

      final indexes = chapters.length > 1
          ? await showOnlineChapterDownloadSelectionDeferred(
              context,
              title: title,
              chapterNames: chapters,
              sourceKey: sourceKey,
              candidateIds: candidates,
              initialStatuses: statuses,
              initialStatusesAreCurrent: initialStatusesAreCurrent,
              refreshStatusesOnQueueChange: false,
            )
          : const <int>[0];
      if (!context.mounted ||
          !isCurrent() ||
          !sourceIsCurrent() ||
          indexes == null ||
          indexes.isEmpty) {
        return null;
      }
      return BatchDownloadEntry(
        key: key,
        title: title,
        enqueue: () => enqueue(indexes),
      );
    },
  );
}
