import 'package:picakeep/comic_source/comic_source.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive_io.dart';

import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_enqueue_receipt.dart';
import 'package:picakeep/foundation/image_pipeline/image_background_notifications.dart';
import 'package:picakeep/foundation/image_pipeline/image_work_scheduler.dart';
import 'package:picakeep/foundation/chapter_download_state.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/download_stream_file.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/image_loader/jm_image_recombine.dart';
import 'package:picakeep/foundation/jm_download_image_encoding.dart';
import 'package:picakeep/foundation/jm_recombine_memory.dart';
import 'package:picakeep/foundation/image_loader/local_jm_page_repair.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/reader_page_source.dart';
import 'package:picakeep/network/managed_image_retry.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/magnet_download/magnet_engine.dart';
import 'package:picakeep/foundation/magnet_download/magnet_engine_factory.dart';
import 'package:picakeep/foundation/magnet_download/magnet_import.dart';
import 'package:picakeep/foundation/pixiv_artifact.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/pixiv_download_root.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_locations.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/untranslated_tags/untranslated_tag_coordinator.dart';
import 'package:picakeep/network/app_dio.dart';
import 'package:picakeep/network/http_image_body.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/eh_network/eh_torrent_models.dart';
import 'package:picakeep/network/eh_network/eh_torrent_network.dart';
import 'package:picakeep/network/eh_network/get_gallery_id.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
// 第十八轮新增源的下载载体与网络层。
import 'package:picakeep/network/komiic_network/komiic_network.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:picakeep/network/pixiv_network/pixiv_network.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:picakeep/tools/download_notification_controller.dart';
import 'package:uuid/uuid.dart';
import 'package:picakeep/comic_source/declarative/runtime.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/runtime_ops.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';

export 'chapter_download_state.dart';

/// Keeps online download writers paused until the migration has settled.
/// Commit only after the new download root has been activated successfully.
class DownloadMigrationWriteLease {
  DownloadMigrationWriteLease._(this._manager, this.from, this.to);

  final OnlineDownloadManager _manager;
  final String from;
  final String to;
  Future<void>? _releaseFuture;

  Future<void> release({bool committed = false}) => _releaseFuture ??=
      _manager._releaseDownloadMigration(this, committed: committed);
}

class OnlineDownloadTask {
  OnlineDownloadTask.declarative(
      {required DeclarativeDetail detail,
      required String installationId,
      required String revision})
      : _comic = null,
        _jmInfo = null,
        _gallery = null,
        _nhentaiComic = null,
        _pixivInfo = null,
        _komiicInfo = null,
        sourceKey = detail.sourceKey,
        _declarativeDetail = detail,
        _installationId = installationId,
        _definitionRevision = revision;
  DeclarativeDetail? _declarativeDetail;
  String? _installationId;
  String? _definitionRevision;
  bool get isDeclarative => _declarativeDetail != null;

  /// JS 源（`custom_js_<key>`）任务：有章节，形态与声明式源一致。
  ///
  /// 为什么不复用 `_declarativeDetail`：两者是**不同的数据模型**
  /// （`DeclarativeDetail extends CustomComic`，[JsComicDetail] 是 venera 式独立
  /// 模型），且声明式任务还要按 `installationId` / `revision` 校验「同一安装实例」，
  /// 而 JS 源一个 key 只有一份安装（同 key 重装＝升级）。硬合并会让分派链里每个
  /// `isDeclarative` 判断都变成两种来源的联合判断。
  ///
  /// [detail] 是**入队时**的作品快照：重启后源可能已升级，队列仍按入队时的章节
  /// 顺序续传（与声明式把 `DeclarativeDetail` 存进队列同一思路）。
  OnlineDownloadTask.jsSource({
    required JsComicDetail detail,
    required this.sourceKey,
    required String sourceName,
  })  : _comic = null,
        _jmInfo = null,
        _gallery = null,
        _nhentaiComic = null,
        _pixivInfo = null,
        _komiicInfo = null,
        _declarativeDetail = null,
        _jsDetail = detail,
        _jsSourceName = sourceName;

  /// JS 源作品快照（仅 JS 任务有效）；队列恢复时由反序列化结果填充。
  JsComicDetail? _jsDetail;

  /// JS 源显示名（安装索引里登记的 `name`），写进已下载记录的 `sourceName`。
  String? _jsSourceName;

  /// 本次运行缓存的源运行时（**不落盘**）。
  ///
  /// 为什么要缓存：`JsSources.runtimeFor` 首次调用会建引擎且没有并发保护；同一
  /// 任务的多页并发取图若各自调用，可能同时建出两个引擎实例（泄漏一个）。缓存
  /// 后「建引擎」只发生在串行的封面/首章解析阶段，页级并发只做 Map 命中。
  JsSourceRuntime? _jsRuntime;

  /// JS 源封面的请求头（入队时向源的 `comic.onImageLoad` 取一次）。
  ///
  /// 为什么要提前取：`taskCoverHeaders` 是**同步 getter**，下载列表/队列页在
  /// build 里直接读它渲染网络封面；而 `onImageLoad` 是异步 JS 调用，build 里
  /// 取不了。不预取的话，防盗链源的队列封面会一直 403 破图 —— 已下载列表的
  /// 封面走本地 `cover.*` 所以看起来正常，只有「下载中」那一屏会坏。
  Map<String, String> _jsCoverHeaders = const {};

  bool get isJsSource => _jsDetail != null;

  JsComicDetail get jsDetail => _jsDetail!;

  /// 展示与队列保留共用明确作品身份，不把任务 UUID 当作品 ID。
  ///
  /// JS 源必须用**真实作品 id**（`comicId`）而不是任务 id：已下载记录的封面身份
  /// 是 `CoverIdentity.fromSource(sourceKey, comicId)`（见 `CustomDownloadedItem`
  /// 的消费侧），这里若用 `js_<哈希>` 当 workId，队列封面归属与已下载条目会分成
  /// 两个身份，表现为「下载完成后封面仍从网络拉、删掉队列条目后封面丢失」。
  CoverIdentity? get coverIdentity => CoverIdentity.fromSource(
      sourceKey,
      isDeclarative
          ? _declarativeDetail!.id
          : isJsSource
              ? _jsDetail!.id
              : taskId,
      installationId: _installationId);
  OnlineDownloadTask.jm({required JmComicInfo jmInfo})
      : _comic = null,
        _jmInfo = jmInfo,
        _gallery = null,
        _nhentaiComic = null,
        _pixivInfo = null,
        _komiicInfo = null,
        sourceKey = 'jm';

  OnlineDownloadTask.picacg({required PicacgComicItem comic})
      : _comic = comic,
        _jmInfo = null,
        _gallery = null,
        _nhentaiComic = null,
        _pixivInfo = null,
        _komiicInfo = null,
        sourceKey = 'picacg';

  OnlineDownloadTask.ehentai({required Gallery gallery})
      : _comic = null,
        _jmInfo = null,
        _gallery = gallery,
        _nhentaiComic = null,
        _pixivInfo = null,
        _komiicInfo = null,
        sourceKey = 'ehentai';

  OnlineDownloadTask.nhentai({required NhentaiComic nhentaiComic})
      : _comic = null,
        _jmInfo = null,
        _gallery = null,
        _nhentaiComic = nhentaiComic,
        _pixivInfo = null,
        _komiicInfo = null,
        sourceKey = 'nhentai';

  /// 第十八轮：Pixiv（**单本多图、无章节**，与 nhentai 同形态）。
  OnlineDownloadTask.pixiv({required PixivComicInfo pixivInfo})
      : _comic = null,
        _jmInfo = null,
        _gallery = null,
        _nhentaiComic = null,
        _pixivInfo = pixivInfo,
        _komiicInfo = null,
        sourceKey = 'pixiv';

  /// 第十八轮：Komiic（**有章节**，与 jm 同形态）。
  ///
  /// sourceKey 用**大写 `'Komiic'`**：这是本项目下载/历史/收藏侧对该源的既有
  /// 约定（见 `download_model.dart` 的 `DownloadType.komiic → 'Komiic'`、
  /// `comic_source_type_registry.dart` 的 4 个历史自定义源 key）。用错大小写会让
  /// 已下载条目与本地收藏静默命不中（表现为"下载完仍是未下载"）。
  OnlineDownloadTask.komiic({required KomiicComicInfo komiicInfo})
      : _comic = null,
        _jmInfo = null,
        _gallery = null,
        _nhentaiComic = null,
        _pixivInfo = null,
        _komiicInfo = komiicInfo,
        sourceKey = 'Komiic';

  PicacgComicItem? _comic;
  JmComicInfo? _jmInfo;
  final Gallery? _gallery;
  final NhentaiComic? _nhentaiComic;
  final PixivComicInfo? _pixivInfo;
  KomiicComicInfo? _komiicInfo;
  final String sourceKey;
  JmDownloadImageEncoding jmImageEncoding =
      readJmDownloadImageEncoding(appdata.settings);

  /// 056：入队时快照当前“JM 图片重组内存上限”。与 [jmImageEncoding] 同款：
  /// 切设置不影响进行中/已入队任务；旧队列缺字段一律回落 128。
  JmRecombineMemoryLimit jmRecombineMemoryLimit =
      readJmRecombineMemoryLimit(appdata.settings);

  // 向前兼容的 comic getter（仅 picacg 任务有效）
  PicacgComicItem get comic => _comic!;

  /// ehentai 画廊载体（仅 ehentai 任务有效）。
  Gallery get gallery => _gallery!;

  /// nhentai 画廊载体（仅 nhentai 任务有效）。
  NhentaiComic get nhentaiComic => _nhentaiComic!;

  /// Pixiv 作品载体（仅 pixiv 任务有效）。
  PixivComicInfo get pixivInfo => _pixivInfo!;

  /// Komiic 作品载体（仅 Komiic 任务有效）。
  KomiicComicInfo get komiicInfo => _komiicInfo!;

  /// 通用 display getters
  String get taskId {
    if (isDeclarative) {
      return declarativeDownloadId(_installationId!, _declarativeDetail!.id);
    }
    if (isJsSource) {
      // 必须与 `loadCompletedDownloads` 落库的 id、`JsReadingData.downloadId`
      // **完全同形**：三者任一处不一致都会让「已下载」判定与本地阅读失效。
      return OnlineDownloadManager.jsDownloadId(sourceKey, _jsDetail!.id);
    }
    switch (sourceKey) {
      case 'jm':
        return 'jm${_jmInfo!.id}';
      case 'ehentai':
        return getGalleryId(_gallery!.link); // 无前缀，与 DownloadedGallery.id 一致
      case 'nhentai':
        return 'nhentai${_nhentaiComic!.id}';
      // 必须与 PixivReadingData.downloadId 一致（`pixiv{id}`），
      // 否则下载完成后 ReadingData.downloaded 恒为 false。
      case 'pixiv':
        return 'pixiv${_pixivInfo!.id}';
      // 必须与 KomiicReadingData.downloadId 一致（`komiic{id}`，**小写前缀**）。
      // 注意本 case 与上面 sourceKey 的大小写不同：sourceKey 侧用 `'Komiic'`
      // 对齐历史/收藏约定，而 downloadId 前缀用小写对齐阅读器。
      case 'Komiic':
        return 'komiic${_komiicInfo!.id}';
      default:
        return _comic!.id;
    }
  }

  String get taskTitle {
    if (isDeclarative) return _declarativeDetail!.title;
    if (isJsSource) return _jsTaskTitle;
    switch (sourceKey) {
      case 'jm':
        return _jmInfo!.title;
      case 'ehentai':
        return _gallery!.title;
      case 'nhentai':
        return _nhentaiComic!.title;
      case 'pixiv':
        return _pixivInfo!.title;
      case 'Komiic':
        return _komiicInfo!.title;
      default:
        return _comic!.title;
    }
  }

  String get taskCover {
    if (isDeclarative) return _declarativeDetail!.cover;
    if (isJsSource) return _jsDetail!.cover;
    switch (sourceKey) {
      case 'jm':
        return _jmInfo!.coverUrl;
      case 'ehentai':
        return _gallery!.coverPath;
      case 'nhentai':
        return _nhentaiComic!.cover;
      case 'pixiv':
        return _pixivInfo!.coverUrl;
      case 'Komiic':
        return _komiicInfo!.coverUrl;
      default:
        return _comic!.cover;
    }
  }

  /// [taskCover] 对应的请求头，**必须按源给**。
  ///
  /// 下载管理器展示的是**在线封面 URL**（不是本地文件），而 `i.pximg.net`
  /// 与 Komiic 的 `/api/image/` 都校验 Referer：缺了直接 403，界面上只剩破图。
  /// 没有防盗链的源看起来一切正常 —— 这正是"只有某些源的封面不显示"的原因。
  Map<String, String> get taskCoverHeaders {
    if (isJsSource) return _jsCoverHeaders;
    switch (sourceKey) {
      case 'jm':
        return getJmImgHeaders();
      case 'ehentai':
        return {
          'Cookie': EhNetwork().cookiesStr,
          'User-Agent': EhNetwork.ehUA,
          'Referer': EhNetwork().ehBaseUrl,
        };
      case 'nhentai':
        return const {'Referer': 'https://nhentai.net/'};
      case 'pixiv':
        return const {
          'Referer': 'https://www.pixiv.net/',
          'User-Agent': PixivNetwork.pixivWebUA,
        };
      case 'Komiic':
        return const {
          'Referer': 'https://komiic.com/',
          'User-Agent': KomiicNetwork.komiicUA,
        };
      default:
        return const <String, String>{};
    }
  }

  /// JS 源作品的展示名；空标题时用作品 id 兜底。
  ///
  /// 为什么不能留空：`taskTitle` 同时是**下载目录名**（`_safeName(taskTitle)`）。
  /// 空串经 `_safeName` 仍是空串，章节目录会退化成下载根本身，随后被
  /// 「章节下载目录超出下载根」的守卫拒绝 —— 一个没填标题的源会让下载直接失败。
  String get _jsTaskTitle {
    final title = _jsDetail!.title.trim();
    return title.isEmpty ? 'JS作品 ${_jsDetail!.id}' : _jsDetail!.title;
  }

  // 并发下载时每张图各自的 token
  final _cancelTokens = <CancelToken>{};
  final _imageAborts = <StreamImageAbortSignal>{};

  /// JS 图片请求的「立即放手」信号（见 [_interruptJsLoads]）。
  final _jsLoadInterrupts = <Completer<void>>[];
  CancelToken? cancelToken;
  int currentEp = 0;
  int totalEps = 0;
  int currentPage = 0;
  int totalPages = 0;
  String currentEpName = '';
  bool completed = false;
  bool cancelled = false;
  bool paused = false;
  bool waitingForNetwork = false;
  String? error;

  /// 磁力任务专用：magnet URI / infohash / 种子显示名（后者仅展示版本）。
  String? magnetUri;
  String? torrentInfoHash;
  String? torrentName;

  /// 磁力任务字节进度（downloadType == 3）；其他下载类型不使用。
  ///
  /// UI 用它把「0/100 虚拟页」翻译成「百分比 + 已下/总量」，避免和逐页下载
  /// 的「第 x/y 页」混淆。
  int magnetReceivedBytes = 0;
  int magnetTotalBytes = 0;

  /// 磁力运行注册：暂停/等网络传 `cancelled=false`，取消/移除传 `true`。
  ///
  /// 只在 `_runEhentaiMagnet` 的 await-for 期间非 null，运行收尾立即置空。置空
  /// 之后就再也不能靠它把 cancel 送到引擎 —— 只有运行中的取消才有这条路径；
  /// 收尾后的取消清理见 [magnetEngineAttached] 与 `_cancelMagnetTask`。
  void Function({required bool cancelled})? onStopRequested;

  /// 本趟磁力运行**当前持有**的引擎实例（与 [onStopRequested] 同生命周期）。
  ///
  /// 取消清理（`_cancelMagnetTask`）靠它决定「要不要自己调一次 `engine.cancel`
  /// 并 await」：非 null 说明这趟运行还没收尾、引擎可能仍在写 `downloadDirectory`，
  /// 必须先让引擎释放再删盘；为 null 说明执行体已收尾（或任务从未运行），
  /// 直接删盘即可，不会与引擎的 `cancel` 并发操作同一会话。
  MagnetEngine? magnetEngineAttached;

  /// 取消尚未走完「收尾 → 清 cancelled」的时间窗标记（仅 `downloadType==3`）。
  ///
  /// `cancel()` 是同步方法，它既清不掉 `cancelled`（清早了任务会被当成未取消），
  /// 又要立刻 `_scheduleNext()`：此时执行体还没收尾，`_running` 已复位，调度器会
  /// **马上**把这条刚被取消的任务再拉起来跑一轮 —— 白做一次 `resume`+`start`，
  /// 把刚被取消的引擎会话重新接回，紧接着又要再取消一次。旧实现里这几乎不显现
  /// （任务在 `start` 后立刻抛中断），但慢异步的“第一轮还没收尾就取消”就会撞上。
  ///
  /// 置位后由 `_finishActiveTask` 统一收口（见 [acceptForMagnetResume]）。
  bool pendingMagnetCancel = false;

  /// 003：暂停计数（每次由「未暂停」进入「已暂停」时 +1，只在 `_pauseOneInner`
  /// 的自增点写入）。
  ///
  /// **存在的理由**：`_OnlineDownloadCancelled` 对 `cancelled` 与 `paused` 是
  /// **同一个异常类型**，异常本身不携带原因；而 `resumeOne` 会在任务真正收尾前
  /// 就把 `paused` 清回 false，catch 里读瞬时字段必然失真（「暂停→立即继续」的
  /// 窗口内收尾 → 被判成用户取消 → 圆圈叉号 + 重启丢条目）。
  ///
  /// 本字段**只增不减、resume 不清**，因此「本次运行期间是否发生过暂停」可以
  /// 用「运行开始时的快照 == 收尾时的当前值」反推，不依赖瞬时标志。Dart 单线程
  /// 事件循环下自增与快照都在同步段内完成，不存在撕裂读。
  int pauseEpoch = 0;

  /// Null is the old whole-book queue format. All indexes stay zero based.
  List<int>? chapterIndexes;
  final Set<int> completedChapters = <int>{};
  final Map<int, int> chapterPageCounts = <int, int>{};
  String? chapterRoot;
  String? chapterDirectory;
  String? chapterRecordId;
  int chapterCancellationGeneration = 0;
  bool chapterRestartAfterUnwind = false;
  // These are commit checkpoints, not deductions from the display currentEp.
  bool _chapterResumeInitialized = false;
  int? _chapterResumeIndex;
  final Set<int> _chapterVerified = <int>{};
  final Set<int> _chapterVerificationPending = <int>{};
  final Set<int> _chapterPreserved = <int>{};
  final Map<int, int> _chapterBytes = <int, int>{};
  final Map<int, int> _chapterCommitRevisions = <int, int>{};
  int _chapterRevision = 0;
  Completer<void>? _chapterCommitDone;
  int _chapterLegacySizeBytes = 0;
  int _chapterCoverBytes = 0;
  bool get isChapterTask =>
      isDeclarative ||
      isJsSource ||
      sourceKey == 'jm' ||
      sourceKey == 'picacg' ||
      sourceKey == 'Komiic';
  List<int> get requestedChapters =>
      chapterIndexes ?? List<int>.generate(totalEps, (index) => index);

  // ehentai 专用：0=逐页，1=归档Original，2=归档Resample，3=磁力
  int downloadType = 0;

  void addToken(CancelToken token) => _cancelTokens.add(token);
  void removeToken(CancelToken token) => _cancelTokens.remove(token);

  void cancelAllTokens() {
    for (final abort in _imageAborts) {
      abort.abort();
    }
    _imageAborts.clear();
    for (final t in _cancelTokens) {
      if (!t.isCancelled) t.cancel('task cancelled');
    }
    _cancelTokens.clear();
    cancelToken?.cancel('task cancelled');
    _interruptJsLoads();
  }

  /// 让进行中的 JS 取图立即放弃等待。
  ///
  /// 为什么需要它：`runtime.loadImageBytes` 内部是宿主 Dio 请求，**没有**可传的
  /// CancelToken（JS 侧接口只给 URL 与 headers），接收超时 30s；不打断的话
  /// 「取消 / 暂停 / 断网」最多要等一个请求自然结束才生效。这里只让 Dart 侧不再
  /// 等：网络请求会在后台自然结束、结果被丢弃，不会留下写了一半的图片文件。
  void _interruptJsLoads() {
    for (final completer in List<Completer<void>>.of(_jsLoadInterrupts)) {
      if (!completer.isCompleted) completer.complete();
    }
    _jsLoadInterrupts.clear();
  }

  void _registerJsLoadInterrupt(Completer<void> completer) =>
      _jsLoadInterrupts.add(completer);

  void _unregisterJsLoadInterrupt(Completer<void> completer) =>
      _jsLoadInterrupts.remove(completer);

  // 测速
  int currentSpeed = 0;
  int _bytesSinceLastSecond = 0;
  Timer? _speedTimer;

  void onData(int length) {
    _bytesSinceLastSecond += length;
  }

  /// 丢弃当前速度窗口里还没被计时器消费的字节（慢速任务 / 暂停期间
  /// `_stopSpeedTimer` 会保留 `currentSpeed`，复位后不要让旧值继续显示）。
  ///
  /// 磁力执行体在新一轮开始时调用：那一轮的首帧只建立字节基线、不产生差量，
  /// 若不清空，上一轮（或暂停前）的残留字节会被算进本轮第一秒。
  void resetSpeedWindow() {
    _bytesSinceLastSecond = 0;
    currentSpeed = 0;
  }

  void startSpeedTimer(void Function() notify) {
    _speedTimer?.cancel();
    _speedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      currentSpeed = _bytesSinceLastSecond;
      _bytesSinceLastSecond = 0;
      notify();
    });
  }

  void stopSpeedTimer() {
    _speedTimer?.cancel();
    _speedTimer = null;
    currentSpeed = 0;
  }

  Map<String, String>? pixivTarget;
  String? pixivBaseName;
  String pixivOperationId = const Uuid().v4();
  String get id => sourceKey == 'pixiv' && pixivTarget != null
      ? '$taskId::${pixivTarget!['libraryId']}::${pixivTarget!['folderId']}::$pixivOperationId'
      : taskId;

  double get progress {
    if (totalEps <= 0) {
      return 0;
    }
    final epProgress =
        totalPages <= 0 ? 0 : currentPage / math.max(totalPages, 1);
    if (isChapterTask && requestedChapters.isNotEmpty) {
      final finished =
          requestedChapters.where(completedChapters.contains).length;
      return ((finished +
                  (completedChapters.contains(currentEp - 1)
                      ? 0
                      : epProgress)) /
              requestedChapters.length)
          .clamp(0, 1)
          .toDouble();
    }
    return ((currentEp - 1).clamp(0, totalEps) + epProgress) / totalEps;
  }

  /// 003：`cancelled` 是否「尚有可恢复进度」。
  ///
  /// 语义分工（**不要把它当成 `progress > 0` 的别名**）：
  /// - **未开始的取消**（用户刚入队就点「取消」/ 批量移除）：没有任何已落盘内容，
  ///   重试等于从头下，给重试入口与写盘都是噪音 → 保持原样（不留、不给入口）。
  /// - **下载中被打断的取消**：已经有页码游标 / 已完成章节 / 章节续传检查点，
  ///   重试能接着下 → 必须留在列表里、必须有入口。
  ///
  /// 这是「写盘过滤」与「重试入口」两处共用的**唯一判定源**，避免两处各写一套
  /// 后再次分叉（本缺陷的成因之一就是同构逻辑分散在四处）。
  bool get hasRecoverableProgress {
    if (completedChapters.isNotEmpty) return true;
    if (currentPage > 0) return true;
    return _chapterResumeInitialized;
  }

  /// 磁力任务「收尾之后取消」的收口：进入已取消终态。
  ///
  /// 为什么不在 `cancel()` 里直接做两件事：
  /// 1. `cancel()` 同步置 `cancelled = true` 后立刻 `_scheduleNext()`，此时执行体
  ///    还在异步收尾（`_running` 已复位），调度器会把这条刚取消的磁力任务再拉起
  ///    一轮（白做 `resume`+`start`，把已取消的引擎会话重新接回）。本方法置
  ///    [pendingMagnetCancel] 让调度器在这段窗口里跳过它。
  /// 2. 执行体收尾后 `_runEhentaiMagnet` 的 `finally` 已把 `onStopRequested` 与
  ///    `magnetEngineAttached` 清空，中断异常走的是 `_settleTaskInterruption`，它
  ///    看到 `cancelled` 为真就不写终态 —— 那这里必须把 `cancelled` 补上，否则
  ///    任务会以「暂停且没被取消」的状态回到列表，用户再点继续只会重下。
  ///
  /// 只在任务本身已是取消态（`cancel()` / `removeAll()` 都先置位）时生效，
  /// 因此 `retry()`（它显式清掉 `cancelled`）不会被残留标记复活。
  void acceptForMagnetResume() {
    if (downloadType != 3 || !pendingMagnetCancel) return;
    pendingMagnetCancel = false;
    cancelled = true;
    paused = false;
    waitingForNetwork = false;
  }
}

String _onlineDownloadRecordSubtitle(DownloadedItem item) {
  if (item.type == DownloadType.ehentai || item.type == DownloadType.nhentai) {
    return resolveDownloadedAuthors(item).join(', ');
  }
  return item.subTitle;
}

/// File-output JM recombiner. Tests inject a failing implementation while the
/// production path still runs selection, raw transport, files, DB and queue.
typedef JmDownloadFileRecombiner = Future<({int length, String extension})>
    Function(
  Uint8List bytes, {
  required String epsId,
  required String scrambleId,
  required String pictureName,
  required String originalExtension,
  required String stagingPath,
  required JmDownloadImageEncoding encoding,
  StreamImageAbortSignal? abortSignal,
});

Future<({int length, String extension})> _defaultJmFileRecombiner(
  Uint8List bytes, {
  required String epsId,
  required String scrambleId,
  required String pictureName,
  required String originalExtension,
  required String stagingPath,
  required JmDownloadImageEncoding encoding,
  StreamImageAbortSignal? abortSignal,
  required int maximumWorkingBytes,
}) =>
    JmRecombine.recombineToFile(
      bytes,
      epsId: epsId,
      scrambleId: scrambleId,
      pictureName: pictureName,
      originalExtension: originalExtension,
      stagingPath: stagingPath,
      encoding: encoding,
      abortSignal: abortSignal,
      maximumWorkingBytes: maximumWorkingBytes,
    );

String _describeChapterFailure(int chapter, Object error) {
  var text = error.toString();
  const prefix = 'Exception: ';
  if (text.startsWith(prefix)) text = text.substring(prefix.length);
  return text.startsWith('第${chapter + 1}章') ? text : '第${chapter + 1}章：$text';
}

/// One aggregated message for isolated JM chapter failures.
class _ChapterFailures implements Exception {
  const _ChapterFailures(this.message);
  final String message;
  @override
  String toString() => message;
}

/// JM page downloads share the 8-slot recombination scheduler with readers.
/// Leave at least one slot free so a `settings[79] = 16` burst cannot make the
/// ninth page receive `ImageWorkQueueExceeded` and fail the whole chapter.
const int _jmMaximumConcurrentDownloadPages = 7;

/// JS 源单章并发取图上限（见 `_runChapterTask` 里 pageConcurrency 的注释）。
///
/// 为什么不跟随 `settings[79]`（1..16）：JS 源的每张图都要在 UI isolate 上执行
/// 源的 `comic.onImageLoad`，并把整张图字节一次性读进内存；把上限压到 3 是
/// 「UI 不卡」与「宿主网络吞吐」之间的折中。内置源没有这个约束，不要照抄到别处。
const int _jsMaximumConcurrentDownloadPages = 3;

// ==========================================================
// JS 源单本漫画（无章节）的下载口径
// ==========================================================
//
// venera 的 `ComicDetails.chapters` 是 **nullable**，「没有章节」是一等概念：
// 画集 / 同人志 / 单行本本来就没有「第 N 话」。`wnacg.js` 只在连载目录
// （`#sr_pub`）存在时才建 `chapters`，单本走到 `else { document.dispose() }`，
// `chapters` 保持 `undefined` → 解析成空 Map。它的 `comic.loadEp` 早就为单本
// 留了退路：
//
// ```js
// loadEp: async (comicId, epId) =>
//   Network.get(`${this.baseUrl}/photos-gallery-aid-${epId || comicId}.html`)
// //                                            epId 为空 → 用 comicId —— 整本
// ```
//
// 所以下载侧要做的不是「拒绝空章节」，而是**把单本当成只有一章的作品**：空
// chapterId 交给源退化成整本，其余（队列、章节状态、落库、断点续传、已下载回读）
// 全部复用既有的「章」链路。阅读侧同一语义见
// `pages/online_comic/js_comic_page.dart` 的 `jsChapterIdAt`。

/// JS 源单本漫画在下载队列 / 落库记录里合成的**唯一一章**的名字。
///
/// 为什么必须有一个名字：队列以「章」为组织单位（`totalEps` /
/// `chapterIndexes` / 落库的 `chapters` 映射都按 0-based 章号），单本要复用整条
/// 链路就得凑出恰好 1 章。取「全部」与本地库对单章产物的既有口径一致
/// （`local_library_static.dart` 的 `_buildLocalEpisodeNames(1)` 返回 `['全部']`），
/// 用户看到的是「全部」而不是一个编造的「第 1 话」。
const String _jsSingleVolumeChapterName = '全部';

/// JS 源作品的**有效章节数**：单本漫画（无章节）按 1 章计。
///
/// `totalEps <= 0` 会被 `normalizeChapterIndexes` 直接判成非法
/// （「没有可下载章节」），单本并不是不可下载，而是**只有一章**。
int _jsEffectiveChapterCount(JsComicDetail detail) =>
    detail.chapters.isEmpty ? 1 : detail.chapters.length;

/// JS 源第 [index]（0-based）章的章节 id；**单本漫画返回空串**。
///
/// 空串是「整本」的合法入参，不是错误值：`comic.loadEp(comicId, '')` 由源自己
/// 退化成整本。这条规则与阅读侧的 `jsChapterIdAt` 必须**同语义** —— 两处都按
/// `chapters.keys.elementAt(index)` 取 id，若一处把空章节当整本、另一处抛
/// RangeError，用户就会遇到「下载能下、点进去读不了」这种前后不一致。
///
/// 越界（`index` 超出 `chapters` 范围）同样返回空串：多章源的越界由调用方在
/// 取图前拦下并报「章节序号超出范围」（`_loadJsChapter`），这里只负责取 id，
/// 不再自己抛。
String _jsChapterIdAt(JsComicDetail detail, int index) {
  if (detail.chapters.isEmpty) return '';
  if (index < 0 || index >= detail.chapters.length) return '';
  return detail.chapters.keys.elementAt(index);
}

/// JS 源每一章的落库/展示名，长度恒为 [_jsEffectiveChapterCount]。
///
/// 单本返回 `['全部']`（唯一那一章）；多章与详情页章节格子、阅读器章节标题
/// 同一口径（`jsChapterDisplayName`：剥隐藏链接、空标题退序号）。
List<String> _jsChapterNames(JsComicDetail detail) {
  if (detail.chapters.isEmpty) {
    return const <String>[_jsSingleVolumeChapterName];
  }
  return [
    for (var index = 0; index < detail.chapters.length; index++)
      jsChapterDisplayName(detail.chapters.values.elementAt(index), index + 1),
  ];
}

/// `downloadType==3` 任务缺少 `torrentInfoHash` / `magnetUri` 时的统一文案。
///
/// 两处共用：队列守卫（`loadQueue` 恢复旧队列时置 `error`）与执行体
/// （`_runEhentaiMagnet` 入口判空抛 `StateError`）。守卫只写 `error` 不阻止
/// `resumeOne`，所以执行体这一层必须自己兜住，且文案要与用户已看到的完全一致。
const String _magnetMissingSeedMessage = '磁力任务缺少种子信息';

class OnlineDownloadManager implements PixivLibraryMergeQueueFence {
  OnlineDownloadManager._() : _jmFileRecombiner = null {
    PixivLibrary.hasPendingDownloads = hasPixivFolderTasks;
    // 合并栅栏必须在单例创建时注册（未注册时 C 的 gate acquire fail-closed）。
    PixivLibraryMergeGate.registerQueueFence(this);
    final notices = DownloadNotificationController.instance;
    notices.onNetworkChanged = handleDownloadNetworkChanged;
    notices.onBackgroundProtectionLost = () {
      final state = WidgetsBinding.instance.lifecycleState;
      if (state != null &&
          state != AppLifecycleState.resumed &&
          _tasks.values.any((t) =>
              !t.completed && !t.cancelled && !t.paused && t.error == null)) {
        pauseAll();
      }
    };
    unawaited(notices.initialize());
  }

  static final OnlineDownloadManager instance = OnlineDownloadManager._();

  /// Offline transport injection still executes selection, files, DB and queue.
  OnlineDownloadManager.forTesting({
    required String downloadRoot,
    Future<Res<List<String>>> Function(String sourceKey, String comicId,
            int chapterIndex, String chapterId)?
        chapterLoader,
    Future<void> Function(String sourceKey, String url, File target,
            Map<String, String> headers)?
        chapterFileWriter,
    void Function(String directory, int chapterIndex)? chapterScanObserver,
    void Function(DownloadNoticeSnapshot snapshot)? noticeObserver,
    Dio? imageDio,
    JmDownloadFileRecombiner? jmRecombiner,
  })  : _imageDio = imageDio,
        // 测试下载器的离线 Dio 同时注入共享封面，不得意外发出真实请求。
        _coverImages =
            // ignore: invalid_use_of_visible_for_testing_member
            imageDio == null ? null : OnlineImageManager.forTesting(imageDio),
        _testDownloadRoot = downloadRoot,
        _chapterLoader = chapterLoader,
    _chapterFileWriter = chapterFileWriter,
    _chapterScanObserver = chapterScanObserver,
    _noticeObserver = noticeObserver,
        _jmFileRecombiner = jmRecombiner {
    PixivLibraryMergeGate.registerQueueFence(this);
  }

  Dio? _imageDio;
  OnlineImageManager? _coverImages;
  String? _testDownloadRoot;
  Future<Res<List<String>>> Function(String, String, int, String)?
      _chapterLoader;
  Future<void> Function(String, String, File, Map<String, String>)?
      _chapterFileWriter;
  void Function(String, int)? _chapterScanObserver;
  void Function(DownloadNoticeSnapshot)? _noticeObserver;
  final JmDownloadFileRecombiner? _jmFileRecombiner;
  Future<void> _chapterEnqueueTail = Future<void>.value();
  Future<void>? _queueLoading;

  final Map<String, OnlineDownloadTask> _tasks = <String, OnlineDownloadTask>{};
  final ValueNotifier<int> version = ValueNotifier<int>(0);
  bool _globalPaused = false;
  bool get isGloballyPaused => _globalPaused;
  bool _running = false; // 串行锁：同时只跑一个任务
  OnlineDownloadTask? _activeTask;
  Future<void>? _activeRun;
  bool _downloadMigrationLocked = false;
  bool get isDownloadMigrationLocked => _downloadMigrationLocked;
  bool _networkAvailable = true;
  bool _queueLoaded = false;

  /// 磁力引擎实例（懒建，跨任务复用）。
  ///
  /// 生产侧**不调 `dispose()`**：79 §4.4 的兜底是 Android 前台服务/进程退出与
  /// Windows aria2 `--stop-with-process=<dart pid>`；`cancel(taskId)` 只释放
  /// 单任务会话。引擎没有 manager 级 dispose，实例缓存在这里即可。
  MagnetEngine? _magnetEngine;
  MagnetEngine get _engine => _magnetEngine ??= createMagnetEngine();
  Future<bool>? _magnetAvailable;

  /// 磁力下载能力查询：首次调用 `isAvailable()` 探活一次并缓存结果。
  ///
  /// 84 的入口只消费这个 Future（不可用/未就绪时禁用磁力项），不要直接
  /// `createMagnetEngine()`——否则每次 UI 重建都会重复探活。
  Future<bool> magnetDownloadSupported() =>
      _magnetAvailable ??= _engine.isAvailable();

  /// Network loss is distinct from a user's pause. Only network waiters resume
  /// automatically; folder/operation identity stays attached to the same task.
  void handleDownloadNetworkChanged(bool online) {
    _networkAvailable = online;
    if (!online) {
      final active = _activeTask;
      if (active != null &&
          !active.completed &&
          !active.cancelled &&
          !active.paused) {
        active.waitingForNetwork = true;
        if (active.isChapterTask) active.chapterCancellationGeneration++;
        active.cancelAllTokens();
      }
    } else {
      for (final task in _tasks.values) {
        if (task.waitingForNetwork && !identical(task, _activeTask)) {
          task.waitingForNetwork = false;
          task.cancelToken = null;
        }
      }
      _scheduleNext();
    }
    _notify();
  }

  void _finishActiveTask(OnlineDownloadTask task) {
    if (task.waitingForNetwork) {
      // If connectivity returned while the cancelled stream was unwinding,
      // retry only after its writes and tokens have been released.
      task.waitingForNetwork = !_networkAvailable;
      task.cancelToken = null;
      if (!task.completed) task.error = null;
    }
    // 磁力「取消 → 收尾」的收口点：消费 pendingMagnetCancel 并落成 cancelled 终态。
    // 必须早于 _running 复位，避免下一拍调度把这条已取消的任务拉起来。
    task.acceptForMagnetResume();
    if (task.isChapterTask && task.chapterRestartAfterUnwind) {
      task.chapterRestartAfterUnwind = false;
      task.error = null;
      task.cancelToken = null;
    }
    if (identical(_activeTask, task)) _activeTask = null;
    _running = false;
  }

  List<OnlineDownloadTask> get tasks => _tasks.values.toList(growable: false);

  /// Flush through the same serialized queue writer used by enqueue. Lifecycle
  /// transitions and tests can await this without racing an older snapshot.
  Future<void> persistQueue() =>
      !_queueLoaded && _tasks.isEmpty ? Future<void>.value() : _saveQueue();

  /// Acquires the scheduling barrier synchronously, then drains existing writes.
  /// Tasks stay paused after release so the user decides when to resume them.
  Future<DownloadMigrationWriteLease> acquireDownloadMigration({
    required String from,
    required String to,
  }) async {
    // Pixiv 库合并（active/journal）期间不再开始下载根迁移（M4）；既有
    // committed 重写语义不变，只是额外早拒。admission 起即拒绝。
    PixivLibraryMergeGate.ensureNoMergeInProgress(
        operation: 'acquireDownloadMigration');
    if (_downloadMigrationLocked) {
      throw StateError('下载目录迁移正在进行，请等待当前迁移结束');
    }
    _downloadMigrationLocked = true;
    try {
      // Startup loads without awaiting. Join that same load before any pause
      // can save an empty in-memory queue over the persisted tasks.
      if (!_queueLoaded || _queueLoading != null) {
        await loadQueue(strict: true);
      }
      pauseAll();
      final activeRun = _activeRun;
      if (activeRun != null) await activeRun;
      await _chapterEnqueueTail;
      await _saveQueue(requireSuccess: true);
      return DownloadMigrationWriteLease._(this, from, to);
    } catch (_) {
      _downloadMigrationLocked = false;
      rethrow;
    }
  }

  Future<void> _releaseDownloadMigration(
    DownloadMigrationWriteLease lease, {
    required bool committed,
  }) async {
    try {
      if (committed) {
        final source = p.normalize(lease.from);
        for (final task in _tasks.values) {
          final root = task.chapterRoot;
          if (root != null && p.equals(p.normalize(root), source)) {
            task.chapterRoot = lease.to;
          }
        }
        await _saveQueue(requireSuccess: true);
      }
    } finally {
      _downloadMigrationLocked = false;
      _notify();
    }
  }

  bool isDownloading(String id) => _tasks.values.any(
      (t) => (t.id == id || t.taskId == id) && !t.completed && !t.cancelled);

  /// 仅供测试：当前是否有一个任务占用串行执行锁。
  ///
  /// 测试需要「等上一趟 runner 完全收尾」再断言暂停/继续/清理，否则
  /// `version` 可能在 `dispose()` 之后仍被在途 runner 通知。
  @visibleForTesting
  bool get isRunningForTesting => _running;

  /// 仅测试用：把队列串行链复位为「当前 Zone 的已完成 Future」。
  ///
  /// 为什么需要：`_chapterEnqueueTail` / `_queueSaveTail` 存的是上一次入队的
  /// Future，它绑定**创建时的 Zone**。`testWidgets` 每个用例独立创建 fake-async
  /// Zone；跨用例复用同一个 `instance` 时，新用例 `.then` 到旧 Zone 完成的 Future
  /// 上，回调被调度回已经结束的旧 Zone，永不执行——表现为后续入队永久排队。
  /// 在用例收尾（真实 Zone）调用本方法后，下个用例的 `.then` 回调落在真实 Zone，
  /// 由 `runAsync` 驱动即可推进。只复位串行链，不动任务与队列加载标志。
  @visibleForTesting
  void debugResetSerialChainsForTesting() {
    _chapterEnqueueTail = Future<void>.value();
    _queueSaveTail = Future<void>.value();
    _queueLoading = null;
  }

  // ── Pixiv 库合并的两阶段队列栅栏（计划 126 §10.1 / §10.4）────────────────
  //
  // admission（门只在 M4/queue 侧）只阻断相关新入队/控制/调度；已经在飞的
  // 队列加载、入队串行尾、队列保存尾照常收尾（期间不启用 hold 写拒绝）。
  // 同步临界段重检无相关未完成任务/activeRun 后，才升级 hold 并按相关条目
  // 快照锁定队列写入。**绝不 pauseAll、不主动保存队列、不改任何 task 状态**。

  /// 本次两阶段栅栏的请求；非 null 即处于 admission。
  PixivLibraryMergeFenceRequest? _pixivMergeFenceRequest;
  bool _pixivMergeFenceHolding = false;

  /// hold 时锁定的相关任务队列条目（id → 状态 + 序列化条目）。
  Map<String, String>? _pixivMergeQueueSnapshot;

  /// `_defaultOnlineDownloadRoot` 的同步缓存，供相关性判断（不额外做异步探活）。
  String? _pixivMergeResolvedDefaultRoot;
  String? _pixivMergeLibraryIdsKey;
  Set<String> _pixivMergeLibraryIdsCache = const <String>{};

  bool get _pixivMergeActive =>
      _pixivMergeFenceRequest != null ||
      PixivLibraryMergeGate.instance.isMergeActive;

  Set<String> _pixivMergeGuardedRoots() {
    final gate = PixivLibraryMergeGate.instance;
    final roots = <String>{};
    for (final root in gate.guardedRoots) {
      final normalized = p.normalize(p.absolute(root));
      if (normalized.isNotEmpty) roots.add(normalized);
    }
    final request = _pixivMergeFenceRequest;
    if (request != null) {
      roots
        ..add(p.normalize(p.absolute(request.from)))
        ..add(p.normalize(p.absolute(request.to)));
    }
    return roots;
  }

  bool _pixivMergePathWithin(String? rawPath, Set<String> roots) {
    final value = rawPath?.trim() ?? '';
    if (value.isEmpty) return false;
    final normalized = p.normalize(p.absolute(value));
    for (final root in roots) {
      if (p.equals(root, normalized) ||
          p.isWithin(root, normalized) ||
          p.isWithin(normalized, root)) {
        return true;
      }
    }
    return false;
  }

  /// 与 C 的根相关性口径一致（含源/目标根的祖先路径、损坏/未安装保守处理），
  /// 并额外覆盖 fence 自己的 admission 请求根（gate 尚未 hold 的窗口）。
  bool _pixivMergePathRelated(String path) {
    if (PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(path)) return true;
    return _pixivMergePathWithin(path, _pixivMergeGuardedRoots());
  }

  Set<String> _pixivMergeLibraryIds(Set<String> roots) {
    final key = (roots.toList()..sort()).join('\u0000');
    if (_pixivMergeLibraryIdsKey == key) return _pixivMergeLibraryIdsCache;
    final ids = <String>{};
    for (final root in roots) {
      try {
        final library = PixivLibrary(root);
        if (!library.registered) continue;
        for (final folder in library.folders(includeInactive: true)) {
          final id = folder.libraryId.trim();
          if (id.isNotEmpty) ids.add(id);
        }
      } catch (_) {
        // 库身份读不到时仍按根路径判定；不因为读失败放宽相关性。
      }
    }
    _pixivMergeLibraryIdsKey = key;
    _pixivMergeLibraryIdsCache = ids;
    return ids;
  }

  /// 任务是否与本次 Pixiv 库合并相关：按目标根/libraryId/folder、章的
  /// chapterRoot、根内暂存（`.pixiv_download_*` 在根内）判断；**不因共享
  /// 全局 `download_queue.json` 判相关**。守卫未安装、journal 损坏或目标无法
  /// 可靠解析时保守按相关处理。
  bool _isPixivMergeRelevantTask(OnlineDownloadTask task) {
    final gate = PixivLibraryMergeGate.instance;
    if (!gate.isGuardInstalled) return true;
    if (gate.hasCorruptJournal) return true;
    final roots = _pixivMergeGuardedRoots();
    if (roots.isEmpty) return false;
    final chapterRoot = task.chapterRoot?.trim() ?? '';
    if (chapterRoot.isNotEmpty && _pixivMergePathRelated(chapterRoot)) {
      return true;
    }
    if (task.sourceKey == 'pixiv') {
      final target = task.pixivTarget;
      if (target == null) return true; // 旧任务没有目标：无法证明无关。
      final rawRoot = target['root']?.trim() ?? '';
      if (rawRoot.isEmpty) return true;
      String resolved;
      try {
        resolved = resolvePixivLibraryRoot(rawRoot);
      } catch (_) {
        return true;
      }
      if (_pixivMergePathRelated(resolved)) return true;
      final libraryId = target['libraryId']?.trim() ?? '';
      if (libraryId.isNotEmpty &&
          _pixivMergeLibraryIds(roots).contains(libraryId)) {
        return true;
      }
      return false;
    }
    if (chapterRoot.isNotEmpty) return false;
    // 尚未解析章目录的任务：按它实际会使用的通用下载根候选判定；候选与
    // 被保护根完全不相交时才可认定无关（不能因全局队列文件判相关）。
    final candidates = <String>{};
    if (_testDownloadRoot != null) candidates.add(_testDownloadRoot!);
    try {
      final configured = effectiveConfiguredDownloadRoot(appdata.settings[22]);
      if (configured.isNotEmpty) candidates.add(configured);
    } catch (_) {
      return true;
    }
    final cached = _pixivMergeResolvedDefaultRoot;
    if (cached != null && cached.isNotEmpty) candidates.add(cached);
    try {
      candidates.add(p.join(App.dataPath, 'download'));
    } catch (_) {}
    if (candidates.isEmpty) return true;
    for (final candidate in candidates) {
      if (_pixivMergePathRelated(candidate)) return true;
    }
    return false;
  }

  /// 第一个相关且未完成的任务（含 active/paused/error/cancelled）。
  OnlineDownloadTask? _pixivMergeBlockingTask() {
    for (final task in _tasks.values) {
      if (task.completed) continue;
      if (_isPixivMergeRelevantTask(task)) return task;
    }
    final active = _activeTask;
    if (active != null && _isPixivMergeRelevantTask(active)) return active;
    return null;
  }

  PixivLibraryMergeBlocked _pixivMergeTaskBlocked(
    OnlineDownloadTask? task, {
    required String operation,
  }) {
    final title = task?.taskTitle ?? '';
    return PixivLibraryMergeBlocked(
      'Pixiv 库正在合并，请先完成或停止合并；此时不能$operation'
      '${title.isEmpty ? '' : '（$title）'}',
      operation: operation,
      reason: 'merge-related-task',
    );
  }

  /// 相关任务上的控制入口：命中即抛明确异常（不静默丢、不改任务状态）。
  void _ensurePixivMergeTaskControl(
      OnlineDownloadTask? task, String operation) {
    if (!_pixivMergeActive || task == null) return;
    if (!_isPixivMergeRelevantTask(task)) return;
    throw _pixivMergeTaskBlocked(task, operation: operation);
  }

  Res<bool>? _pixivMergeBlockedEnqueue(OnlineDownloadTask task) {
    if (!_pixivMergeActive) return null;
    if (!_isPixivMergeRelevantTask(task)) return null;
    return const Res<bool>.error(
      'Pixiv 库正在合并，请先完成或停止合并后再添加相关下载',
    );
  }

  /// 给 `_saveQueueNow` 用：相关任务的当前状态与序列化条目是否与 hold 时的
  /// 锁定快照逐字节一致。无关条目可以变化（无关任务继续正常保存队列）。
  Map<String, String> _pixivMergeQueueLockSnapshot() {
    final snapshot = <String, String>{};
    for (final task in _tasks.values) {
      if (!_isPixivMergeRelevantTask(task)) continue;
      final persisted = !task.completed && _shouldPersist(task);
      snapshot[task.id] = jsonEncode({
        'completed': task.completed,
        'persisted': persisted,
        if (persisted) 'entry': _queueEntryForTask(task),
      });
    }
    return snapshot;
  }

  void _ensurePixivMergeQueueSnapshotUnchanged() {
    if (!_pixivMergeFenceHolding) return;
    final locked = _pixivMergeQueueSnapshot ?? const <String, String>{};
    final current = _pixivMergeQueueLockSnapshot();
    var same = locked.length == current.length;
    if (same) {
      for (final entry in locked.entries) {
        if (current[entry.key] != entry.value) {
          same = false;
          break;
        }
      }
    }
    if (!same) {
      throw const PixivLibraryMergeBlocked(
        'Pixiv 库合并 hold 期间相关任务的队列条目/状态发生变化，拒绝保存下载队列',
        reason: 'merge-queue-snapshot-changed',
        operation: 'saveQueue',
      );
    }
  }

  /// 写下载队列/打开下载库前按根/相关任务判断；未命中则放行（普通任务照常）。
  void _ensurePixivMergeWritableRoot(String rootPath, String operation) {
    // 未安装/损坏/命中：由统一 gate 给出可识别异常（fail-closed）；admission
    // 阶段照常放行既有写者收尾；无关根不受影响。
    PixivLibraryMergeGate.ensureWritersAllowed(rootPath, operation: operation);
  }

  /// 合并 admission/hold/journal 下，路径是否命中本次相关根（含子路径）。
  /// 用于新开始的控制动作（如 fixDirectoryNames），admission 起即拒绝。
  bool _pixivMergePathBlocked(String path) {
    final gate = PixivLibraryMergeGate.instance;
    if (!gate.isGuardInstalled) return true;
    if (!gate.isMergeActive) return false;
    return _pixivMergePathRelated(path);
  }

  @override
  Future<void> acquirePixivLibraryMergeFence(
      PixivLibraryMergeFenceRequest request) async {
    if (_pixivMergeFenceRequest != null) {
      throw const PixivLibraryMergeBlocked(
        '已存在进行中的 Pixiv 库合并队列栅栏，拒绝并发',
        reason: 'merge-fence-active',
        operation: 'acquirePixivLibraryMergeFence',
      );
    }
    if (_downloadMigrationLocked) {
      throw const PixivLibraryMergeBlocked(
        '下载目录迁移正在进行，请先完成后再开始 Pixiv 库合并',
        reason: 'download-migration-locked',
        operation: 'acquirePixivLibraryMergeFence',
      );
    }
    // 在任意 await 之前同步装 admission；并在同一个同步段拍下 tail 快照，
    // 保证 admission 前已排队的入队/保存都在等待范围内。
    final admissionLoading = _queueLoading;
    final admissionEnqueueTail = _chapterEnqueueTail;
    final admissionSaveTail = _queueSaveTail;
    _pixivMergeFenceRequest = request;
    _pixivMergeFenceHolding = false;
    _pixivMergeQueueSnapshot = null;
    try {
      // (i) admission：同步检查相关 activeRun/未完成任务 → 立即中止、无副作用。
      final blockedNow = _pixivMergeBlockingTask();
      if (blockedNow != null) {
        throw _pixivMergeTaskBlocked(blockedNow,
            operation: '开始 Pixiv 库合并（存在相关未完成任务）');
      }
      // 只等待 admission 时已在飞的加载/入队尾/保存尾正常收尾。
      if (admissionLoading != null) {
        try {
          await admissionLoading;
        } catch (error) {
          throw PixivLibraryMergeBlocked(
            '下载队列加载失败，不能开始 Pixiv 库合并：$error',
            reason: 'merge-queue-load-failed',
            operation: 'acquirePixivLibraryMergeFence',
          );
        }
      }
      try {
        await admissionEnqueueTail;
      } catch (_) {
        // 已排队入队自身报错不等于队列不可用；随后重检任务快照。
      }
      try {
        await admissionSaveTail;
      } catch (_) {}
      // (ii) 以下到 hold 置位之间**不得 await**：同步重检与原子升级。
      if (!identical(_pixivMergeFenceRequest, request)) {
        throw const PixivLibraryMergeBlocked(
          'Pixiv 库合并队列栅栏在等待队列尾期间被释放/替换',
          reason: 'merge-fence-released',
          operation: 'acquirePixivLibraryMergeFence',
        );
      }
      final blockedAfter = _pixivMergeBlockingTask();
      if (blockedAfter != null) {
        throw _pixivMergeTaskBlocked(blockedAfter,
            operation: '开始 Pixiv 库合并（等待尾后出现相关未完成任务）');
      }
      _pixivMergeQueueSnapshot = _pixivMergeQueueLockSnapshot();
      _pixivMergeFenceHolding = true;
    } catch (_) {
      if (identical(_pixivMergeFenceRequest, request)) {
        _pixivMergeFenceRequest = null;
        _pixivMergeFenceHolding = false;
        _pixivMergeQueueSnapshot = null;
      }
      rethrow;
    }
  }

  @override
  Future<void> releasePixivLibraryMergeFence(
      PixivLibraryMergeFenceRequest request) async {
    final current = _pixivMergeFenceRequest;
    if (current == null) return;
    if (current.from != request.from ||
        current.to != request.to ||
        current.resuming != request.resuming) {
      return; // 不是本次栅栏：不误清其他持有者的状态。
    }
    // 只清自有 admission/hold 状态：不 pause、不保存队列、不改任务/target。
    _pixivMergeFenceRequest = null;
    _pixivMergeFenceHolding = false;
    _pixivMergeQueueSnapshot = null;
  }

  /// Returns the existing receipt when the selected single-work download is
  /// already queued or present in the current local-library indexes.
  ///
  /// This is intentionally used by batch selection only. Ordinary detail-page
  /// enqueue behavior remains unchanged.
  Future<DownloadEnqueueReceipt?> existingBatchSingleWorkReceipt({
    required String sourceKey,
    required List<String> candidateIds,
  }) async {
    final source = sourceKey.toLowerCase();
    final candidates = candidateIds.where((id) => id.trim().isNotEmpty).toSet();
    if (candidates.isEmpty) throw const FormatException('缺少作品下载标识');
    if (!_queueLoaded) await loadQueue(strict: true);

    if (source == 'pixiv') {
      final library = PixivLibrary(effectivePixivDownloadRoot());
      final target = library.registered ? library.defaultFolder : null;
      final taskId = candidates.firstWhere(
        (id) => id.startsWith('pixiv'),
        orElse: () => '',
      );
      if (taskId.isEmpty) throw const FormatException('Pixiv 下载标识无效');
      if (target != null &&
          _tasks.values.any((task) =>
              task.sourceKey.toLowerCase() == source &&
              task.taskId == taskId &&
              !task.completed &&
              !task.cancelled &&
              task.pixivTarget?['libraryId'] == target.libraryId &&
              task.pixivTarget?['folderId'] == target.id)) {
        return const DownloadEnqueueReceipt(DownloadEnqueueStatus.existing);
      }
      if (target != null &&
          _pixivRecordExists(library.find(target.id, taskId))) {
        return const DownloadEnqueueReceipt(DownloadEnqueueStatus.existing);
      }
      return null;
    }

    if (_tasks.values.any((task) =>
        task.sourceKey.toLowerCase() == source &&
        candidates.contains(task.taskId))) {
      return const DownloadEnqueueReceipt(DownloadEnqueueStatus.existing);
    }
    if (await _hasDownloadedSingleWork(candidates)) {
      return const DownloadEnqueueReceipt(DownloadEnqueueStatus.existing);
    }
    return null;
  }

  Future<bool> _hasDownloadedSingleWork(Iterable<String> candidateIds) async {
    final local = LocalLibraryManager().findCachedByCandidates(candidateIds);
    if (local?.localStorageExists == true) return true;

    final manager = DownloadManager();
    await manager.init();
    return manager.resolveExistingId(candidateIds) != null;
  }

  bool _pixivRecordExists(PixivRecord? record) {
    if (record == null) return false;
    try {
      return File(record.path).existsSync() ||
          Directory(record.path).existsSync();
    } catch (_) {
      return false;
    }
  }

  Future<List<DownloadedItem>> loadCompletedDownloads() async {
    final roots = await _effectiveDownloadRoots();
    final items = <DownloadedItem>[];
    for (final root in roots) {
      final dbPath = '$root${Platform.pathSeparator}download.db';
      if (!File(dbPath).existsSync()) {
        continue;
      }
      try {
        final db = sqlite3.open(dbPath);
        try {
          final rows = db.select('select * from download;');
          for (final row in rows) {
            final id = row['id']?.toString() ?? '';
            final rawJson = row['json']?.toString() ?? '';
            final timeMs = row['time'] as int?;
            final directory = row['directory']?.toString() ?? id;
            final parsed = parseDownloadedItemRecordJson(
              id,
              rawJson,
              time: timeMs == null
                  ? null
                  : DateTime.fromMillisecondsSinceEpoch(timeMs),
              directory: directory,
            );
            if (parsed is DownloadedJmComic) {
              items.add(
                OnlineDownloadedJmComic.fromDownloadedJmComic(
                  parsed,
                  rootPath: root,
                  directoryName: directory,
                ),
              );
            } else if (parsed is DownloadedGallery) {
              items.add(
                OnlineDownloadedGallery.fromDownloadedGallery(
                  parsed,
                  rootPath: root,
                  directoryName: directory,
                ),
              );
            } else if (parsed is NhentaiDownloadedComic) {
              items.add(
                OnlineDownloadedNhentai.fromNhentaiDownloadedComic(
                  parsed,
                  rootPath: root,
                  directoryName: directory,
                ),
              );
            } else if (parsed is DownloadedComic) {
              items.add(
                OnlineDownloadedComic.fromDownloadedComic(
                  parsed,
                  rootPath: root,
                  directoryName: directory,
                ),
              );
            } else if (parsed is CustomDownloadedItem) {
              // 自定义源（Pixiv / Komiic / 后续注册的第三方源）。
              //
              // 与上面四个分支是**并列的具体类**（都直接 extends DownloadedItem），
              // 互不命中，顺序不影响结果；可读性上放最后是因为它是"兜底那一类"。
              //
              // 之前这里**一个分支都没有**：自定义源条目根本进不了 online 列表，
              // 只能落到老 DownloadManager 的 `CustomDownloadedItem`
              // （阅读数据没有目录路径）→ 症状是"列表看得见、点进去打不开"。
              items.add(
                OnlineDownloadedCustom.fromCustomDownloadedItem(
                  parsed,
                  rootPath: root,
                  directoryName: directory,
                ),
              );
            }
          }
        } finally {
          db.dispose();
        }
      } catch (error, stackTrace) {
        LogManager.addLog(
          LogLevel.warning,
          'OnlineDownload',
          'Failed to load online downloads from $root\n$error\n$stackTrace',
        );
      }
    }
    await _observeUntranslatedTags(items, context: 'local');
    return dedupeDownloadItemsById(items);
  }

  /// 按 [DownloadedItem.id] 去重，**同 id 时优先保留「实体真实存在」的那条**。
  ///
  /// ## 为什么不是"保留先出现的"
  ///
  /// 同一个 id 可能同时出现在多个下载根里（用户改过下载目录、或把 Pixiv 专属
  /// 目录指到已有数据时，**旧根里的 db 不会被清理**）。而根集合的插入顺序是
  /// `{默认根, settings[22], settings[pixivDownloadDirSettingIndex]}` —— **默认根永远排在最前**，
  /// 于是"保留先出现的"会**稳定地选中坏的那一条**。
  ///
  /// 真机实证（41 号）：`jm1476671` 在内部默认根里的记录拼出的路径
  /// `/data/user/0/…/files/download/(C108)…` **根本不存在**，
  /// 阅读时 `loadEpNetwork` 里 `dir.exists()` 为假 → 静默返回空 →
  /// 界面只显示"未知错误"；而正确的那条（在 `settings[22]` 里）被这里丢掉了。
  ///
  /// 现在按"磁盘上真的有这个实体"来选；两条都在或都不在时保留先出现的
  /// （退化为旧行为，不引入新的不确定性）。
  static List<DownloadedItem> dedupeDownloadItemsById(
    List<DownloadedItem> items,
  ) {
    final byId = <String, DownloadedItem>{};
    for (final item in items) {
      final existing = byId[item.id];
      if (existing == null) {
        byId[item.id] = item;
        continue;
      }
      if (!downloadedItemEntityExists(existing) &&
          downloadedItemEntityExists(item)) {
        byId[item.id] = item;
      }
    }
    // LinkedHashMap 保序：被替换的 key 位置不变，列表顺序与去重前一致。
    return byId.values.toList(growable: false);
  }

  /// 这条记录的本地实体是否真的在磁盘上（去重与诊断共用）。
  ///
  /// 判据取 [DownloadedItem.fileSystemPath]：五个 `Online*` 包装类都把它实现成
  /// `rootDirectoryPath`（即 `rootPath/directoryName`），而基类默认返回 `null`
  /// —— 老家族（`download_model.dart` 里的 `DownloadedComic` 等）没有路径概念，
  /// 一律视为"不存在"，去重时让位给有路径的那条。
  static bool downloadedItemEntityExists(DownloadedItem item) {
    final path = item.fileSystemPath?.trim() ?? '';
    if (path.isEmpty) {
      return false;
    }
    try {
      return File(path).existsSync() || Directory(path).existsSync();
    } catch (_) {
      return false;
    }
  }

  Future<void> _observeUntranslatedTags(
    Iterable<DownloadedItem> items, {
    required String context,
  }) async {
    final supported = items
        .where((item) =>
            item.type == DownloadType.ehentai ||
            item.type == DownloadType.nhentai)
        .toList(growable: false);
    if (supported.isEmpty) return;
    try {
      if (!tagTranslationsReady) {
        try {
          await loadTagTranslations();
        } catch (_) {
          // The collector keeps a bounded observation queue until retry.
        }
      }
      if (tagTranslationsReady) {
        await UntranslatedTagCoordinator.instance.flushPending();
      }
      final operationId = '$context-${const Uuid().v4()}';
      for (final item in supported) {
        final source = switch (item.type) {
          DownloadType.ehentai => 'ehentai',
          DownloadType.nhentai => 'nhentai',
          _ => '',
        };
        if (source.isEmpty) continue;
        final categorized = item is NhentaiDownloadedComic
            ? item.categorizedTags
            : const <String, List<String>>{};
        final comicId = item is NhentaiDownloadedComic ? item.comicID : item.id;
        await UntranslatedTagCoordinator.instance.observe(
          UntranslatedTagObservation(
            source: source,
            comicId: comicId,
            operationId: operationId,
            context: context,
            flat: item.tags,
            categorized: categorized,
          ),
        );
      }
    } catch (_) {
      // Collection must not fail a download or a list restore.
    }
  }

  void cancel(String id) {
    final task = _tasks[id];
    if (task == null || task.completed || task.cancelled) return;
    _ensurePixivMergeTaskControl(task, '取消相关下载任务');
    task.cancelled = true;
    if (task.isChapterTask) {
      task.chapterCancellationGeneration++;
      task.chapterRestartAfterUnwind = false;
    }
    task.cancelAllTokens();
    task.onStopRequested?.call(cancelled: true);
    if (task.downloadType == 3) {
      // 挡住紧随其后的 `_scheduleNext()`：执行体收尾前不要把刚取消的磁力任务
      // 再拉起一轮（见 OnlineDownloadTask.acceptForMagnetResume）。
      task.pendingMagnetCancel = true;
      unawaited(_cancelMagnetTask(task));
    }
    unawaited(_saveQueue());
    _scheduleNext();
    _notify();
  }

  void pauseOne(String id) {
    final task = _tasks[id];
    if (task == null || task.completed || task.cancelled || task.paused) return;
    _ensurePixivMergeTaskControl(task, '暂停相关下载任务');
    _pauseTaskInner(task);
    unawaited(_saveQueue());
    _notify();
  }

  /// 003：把「一个未暂停、未完成的任务置为暂停」的全部副作用收敛到一处。
  ///
  /// 存在的理由：暂停有两个入口（用户点单条暂停 `pauseOne`、App 进后台全局暂停
  /// `pauseAll`），而 003 要求「任何一次暂停都要留下不会被 resume 清除的凭据」。
  /// 若在两个入口各写一次自增，漏掉一个就会重新长出「暂停被误判成取消」的缺陷
  /// —— 这正是本缺陷的结构性成因（同构判定散落四处）。调用方负责 `_saveQueue`
  /// 与 `_notify`，因为两者的合并粒度不同（`pauseAll` 只在循环外做一次）。
  void _pauseTaskInner(OnlineDownloadTask task) {
    task.paused = true;
    // 凭据：只增不减，`resumeOne` / `resumeAll` 都不重置它。
    task.pauseEpoch++;
    if (task.isChapterTask) {
      task.chapterCancellationGeneration++;
      task.chapterRestartAfterUnwind = false;
    }
    task.cancelAllTokens();
    task.onStopRequested?.call(cancelled: false);
    task.stopSpeedTimer();
  }

  /// Disabling a source pauses unfinished work without deleting progress.
  void pauseSource(String key) {
    final matching = _tasks.values
        .where((task) =>
            task.sourceKey.toLowerCase() == key.toLowerCase() &&
            !task.completed &&
            !task.cancelled &&
            !task.paused)
        .toList();
    // 先全部重检，避免暂停了一部分无关任务后才发现相关任务被拒。
    for (final task in matching) {
      _ensurePixivMergeTaskControl(task, '按来源暂停相关下载任务');
    }
    for (final task in matching) {
      pauseOne(task.id);
    }
  }

  bool _sourceEnabled(String key) =>
      ComicSource.find(key.toLowerCase())?.isEnabled ?? true;

  void resumeOne(String id) {
    if (_downloadMigrationLocked) return;
    final task = _tasks[id];
    if (task == null || task.completed || task.cancelled || !task.paused) {
      return;
    }
    if (!_sourceEnabled(task.sourceKey)) return;
    _ensurePixivMergeTaskControl(task, '继续相关下载任务');
    task.paused = false;
    if (task.isChapterTask && identical(_activeTask, task)) {
      task.chapterRestartAfterUnwind = true;
    }
    task.cancelled = false;
    task.cancelToken = null;
    unawaited(_saveQueue());
    _scheduleNext();
    _notify();
  }

  void moveToFront(String id) {
    final existing = _tasks[id];
    if (existing == null) return;
    _ensurePixivMergeTaskControl(existing, '调整相关下载任务顺序');
    final task = _tasks.remove(id);
    if (task == null) return;
    final reordered = <String, OnlineDownloadTask>{id: task, ..._tasks};
    _tasks
      ..clear()
      ..addAll(reordered);
    unawaited(_saveQueue());
    _scheduleNext();
    _notify();
  }

  void cancelAll(List<String> ids) {
    for (final id in ids) {
      final task = _tasks[id];
      if (task == null || task.completed || task.cancelled) continue;
      _ensurePixivMergeTaskControl(task, '批量取消相关下载任务');
    }
    for (final id in ids) {
      cancel(id);
    }
  }

  void removeAll(List<String> ids) {
    for (final id in ids) {
      final task = _tasks[id];
      if (task == null) continue;
      _ensurePixivMergeTaskControl(task, '移除相关下载任务');
    }
    for (final id in ids) {
      final task = _tasks.remove(id);
      if (task != null && !task.completed) {
        task.cancelled = true;
        if (task.isChapterTask) {
          task.chapterCancellationGeneration++;
          task.chapterRestartAfterUnwind = false;
        }
        task.cancelAllTokens();
        task.onStopRequested?.call(cancelled: true);
        if (task.downloadType == 3) {
          // 任务已从 _tasks 摘除，调度器不会再拉它，无需 pendingMagnetCancel；
          // 但仍要「先让引擎释放 → 再删目录」。
          unawaited(_cancelMagnetTask(task));
        }
      }
    }
    unawaited(_saveQueue());
    _notify();
  }

  void pauseAll() {
    for (final task in _tasks.values) {
      if (task.completed || task.cancelled || task.error != null) continue;
      _ensurePixivMergeTaskControl(task, '暂停全部下载任务');
    }
    _globalPaused = true;
    for (final task in _tasks.values) {
      if (!task.completed && !task.cancelled && task.error == null) {
        _pauseTaskInner(task);
      }
    }
    unawaited(_saveQueue());
    _notify();
  }

  void resumeAll() {
    if (_downloadMigrationLocked) return;
    for (final task in _tasks.values) {
      if (!task.paused) continue;
      _ensurePixivMergeTaskControl(task, '继续全部下载任务');
    }
    _globalPaused = false;
    for (final task in _tasks.values) {
      if (task.paused &&
          !task.completed &&
          !task.cancelled &&
          _sourceEnabled(task.sourceKey)) {
        task.paused = false;
        if (task.isChapterTask && identical(_activeTask, task)) {
          task.chapterRestartAfterUnwind = true;
        }
        task.cancelled = false;
        task.cancelToken = null;
      }
    }
    unawaited(_saveQueue());
    _scheduleNext();
    _notify();
  }

  void retry(String id) {
    if (_downloadMigrationLocked) return;
    final task = _tasks[id];
    if (task == null || task.completed) return;
    _ensurePixivMergeTaskControl(task, '重试相关下载任务');
    task.error = null;
    if (task.isChapterTask && identical(_activeTask, task)) {
      task.chapterCancellationGeneration++;
      task.chapterRestartAfterUnwind = true;
    }
    task.cancelled = false;
    task.paused = false;
    task.cancelToken = null;
    _scheduleNext();
    _notify();
  }

  void clearFinished() {
    for (final task in _tasks.values) {
      if (!task.completed && !task.cancelled) continue;
      _ensurePixivMergeTaskControl(task, '清理相关已完成下载任务');
    }
    _tasks.removeWhere((_, t) => t.completed || t.cancelled);
    unawaited(_saveQueue());
    _notify();
  }

  bool _chapterSourceMatches(DownloadedItem item, String source) {
    if (source == 'jm') return item.type == DownloadType.jm;
    if (source == 'picacg') return item.type == DownloadType.picacg;
    return item is CustomDownloadedItem &&
        item.sourceKey.toLowerCase() == source;
  }

  Future<List<_ChapterRecord>> _chapterRecords(
      String source, List<String> candidateIds, int chapterCount,
      {bool verifyFiles = true}) async {
    final configuredRoot = effectiveConfiguredDownloadRoot(appdata.settings[22]);
    final roots = <String>{
      await _defaultOnlineDownloadRoot(),
      if (_testDownloadRoot == null && configuredRoot.isNotEmpty) configuredRoot,
      if (_testDownloadRoot == null && DownloadManager().path != null)
        DownloadManager().path!,
    };
    final ids = candidateIds.where((id) => id.trim().isNotEmpty).toSet();
    if (ids.isEmpty) throw const FormatException('缺少源站作品标识');
    // A cached local item may point at a previously configured download root.
    final cached = _testDownloadRoot == null
        ? LocalLibraryManager().findCachedByCandidates(ids)
        : null;
    if (cached?.sourceDbPath != null) {
      roots.add(p.dirname(cached!.sourceDbPath!));
      if (cached.sourceDbId != null) ids.add(cached.sourceDbId!);
    }
    final records = <_ChapterRecord>[];
    for (final root in roots) {
      final dbPath = p.join(root, 'download.db');
      if (!await File(dbPath).exists()) continue;
      final db = sqlite3.open(dbPath);
      try {
        final placeholders = List.filled(ids.length, '?').join(',');
        final rows = db.select(
          'select id, directory, json from download where id in ($placeholders)',
          ids.toList(),
        );
        for (final row in rows) {
          final raw = jsonDecode(row['json'] as String);
          if (raw is! Map) throw const FormatException('已下载记录格式错误');
          final json = Map<String, dynamic>.from(raw);
          final id = row['id'].toString();
          final directory = row['directory']?.toString() ?? id;
          final item =
              parseDownloadedItemRecordData(id, json, directory: directory);
          if (item == null) throw const FormatException('无法读取已下载章节记录');
          if (!_chapterSourceMatches(item, source)) continue;
          final path = p.normalize(p.join(root, directory));
          // Records are relative to the DB root. Never follow a corrupt escape.
          if (!p.isWithin(p.normalize(root), path)) {
            throw const FormatException('已下载记录目录超出下载根');
          }
          final counts = <int, int>{};
          final rawCounts = json['chapterPageCounts'];
          if (rawCounts is Map) {
            for (final entry in rawCounts.entries) {
              final index = int.tryParse(entry.key.toString());
              final count = int.tryParse(entry.value.toString());
              if (index != null && count != null && count > 0) {
                counts[index] = count;
              }
            }
          }
          final completed = <int>{};
          final bytes = <int, int>{};
          final rawBytes = json['chapterPageBytes'];
          if (rawBytes is Map) {
            for (final entry in rawBytes.entries) {
              final index = int.tryParse(entry.key.toString());
              final length = int.tryParse(entry.value.toString());
              if (index != null && length != null && length >= 0) {
                bytes[index] = length;
              }
            }
          }
          for (final index in item.downloadedEps) {
            if (index < 0 || index >= chapterCount) continue;
            if (!verifyFiles) {
              completed.add(index);
            } else {
              final inspected =
                  await _inspectChapterFiles(path, index, counts[index]);
              if (inspected.complete) {
                completed.add(index);
                bytes[index] = inspected.bytes;
              }
            }
          }
          records.add(_ChapterRecord(root, directory, id, completed, counts,
              bytes, ((item.comicSize ?? 0) * 1024 * 1024).round()));
        }
      } finally {
        db.dispose();
      }
    }
    records.sort((a, b) => b.completed.length.compareTo(a.completed.length));
    return records;
  }

  Future<bool> _chapterFilesComplete(
          String root, int index, int? expected) async =>
      (await _inspectChapterFiles(root, index, expected)).complete;

  Future<({bool complete, int bytes})> _inspectChapterFiles(
      String root, int index, int? expected) async {
    final directory = Directory(p.join(root, '${index + 1}'));
    _chapterScanObserver?.call(directory.path, index);
    if (!await directory.exists()) return (complete: false, bytes: 0);
    final pages = <int>{};
    var bytes = 0;
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File) continue;
      final match = RegExp(r'^(\d+)\.(?:png|webp|jpe?g|gif|avif|bmp)$',
              caseSensitive: false)
          .firstMatch(p.basename(entity.path));
      if (match != null) {
        final length = await entity.length();
        if (length > 0) {
          pages.add(int.parse(match.group(1)!));
          bytes += length;
        }
      }
    }
    if (pages.isEmpty) return (complete: false, bytes: 0);
    // Old records have no authoritative source page count: detect visible gaps,
    // but do not claim to prove that an unknown final page exists.
    final count = expected ?? pages.reduce(math.max);
    return (
      complete:
          count > 0 && List.generate(count, (i) => i + 1).every(pages.contains),
      bytes: bytes,
    );
  }

  Future<Map<int, ChapterDownloadStatus>> chapterStatuses({
    required String sourceKey,
    required List<String> candidateIds,
    required int chapterCount,
  }) async {
    final source = sourceKey.toLowerCase();
    if (!['jm', 'picacg', 'komiic'].contains(source) &&
        !source.startsWith('custom_')) {
      throw const FormatException('该来源不支持选择章节');
    }
    if (chapterCount < 0) throw const FormatException('章节数量无效');
    if (!_queueLoaded) {
      await loadQueue(strict: true);
    }
    final matchingTasks = _tasks.values
        .where((task) =>
            task.isChapterTask &&
            task._chapterResumeInitialized &&
            task.sourceKey.toLowerCase() == source &&
            candidateIds.contains(task.taskId))
        .toList();
    for (final task in matchingTasks) {
      await task._chapterCommitDone?.future;
    }
    final checkpointsBeforeScan = {
      for (final task in matchingTasks)
        task: {
          for (final index in task._chapterVerified)
            index: task._chapterCommitRevisions[index] ?? 0,
        },
    };
    final records = await _chapterRecords(source, candidateIds, chapterCount);
    var revoked = false;
    // This explicit status check is the file-change detection boundary. Normal
    // resume trusts durable checkpoints; a scan finding a missing file revokes
    // the affected checkpoint and sends that chapter through the normal writer.
    for (final task in matchingTasks) {
      // A DB row read before a concurrent commit must not revoke that commit.
      await task._chapterCommitDone?.future;
      final matching = records.where((record) =>
          record.root == task.chapterRoot &&
          record.directory == task.chapterDirectory);
      final onDisk =
          matching.isEmpty ? const <int>{} : matching.first.completed;
      final before = checkpointsBeforeScan[task]!;
      final missing = before.keys
          .where((index) =>
              task._chapterVerified.contains(index) &&
              (task._chapterCommitRevisions[index] ?? 0) == before[index] &&
              !onDisk.contains(index))
          .toSet();
      for (final index in missing) {
        task._chapterVerified.remove(index);
        task._chapterPreserved.remove(index);
        task._chapterVerificationPending.remove(index);
        task.completedChapters.remove(index);
        task._chapterBytes.remove(index);
        task._chapterCommitRevisions.remove(index);
      }
      if (missing.isNotEmpty) {
        task._chapterResumeIndex = missing.reduce(math.min);
        revoked = true;
      }
    }
    if (revoked) await _saveQueue(requireSuccess: true);
    final statuses = <int, ChapterDownloadStatus>{
      for (final record in records)
        for (final index in record.completed)
          index: ChapterDownloadStatus.downloaded,
    };
    for (final task in _tasks.values) {
      if (task.sourceKey.toLowerCase() != source ||
          !candidateIds.contains(task.taskId) ||
          task.cancelled ||
          task.completed) {
        continue;
      }
      for (final index in task.requestedChapters) {
        if (index < 0 || index >= chapterCount || statuses.containsKey(index)) {
          continue;
        }
        statuses[index] = task.error != null
            ? ChapterDownloadStatus.failed
            : task.paused || task.waitingForNetwork || _globalPaused
                ? ChapterDownloadStatus.paused
                : identical(_activeTask, task) && task.currentEp - 1 == index
                    ? ChapterDownloadStatus.downloading
                    : ChapterDownloadStatus.queued;
      }
    }
    return statuses;
  }

  Future<Res<bool>> _enqueueChapters(OnlineDownloadTask incoming,
      List<int>? selection, List<String> candidates) {
    if (_downloadMigrationLocked) return _migrationEnqueueRejected();
    final mergeBlocked = _pixivMergeBlockedEnqueue(incoming);
    if (mergeBlocked != null) return Future<Res<bool>>.value(mergeBlocked);
    final next = _chapterEnqueueTail.then((_) async {
      if (_downloadMigrationLocked) {
        return const Res<bool>.error('下载目录迁移正在进行，请完成后再添加下载');
      }
      try {
        final selected = normalizeChapterIndexes(selection, incoming.totalEps);
        final statuses = await chapterStatuses(
            sourceKey: incoming.sourceKey,
            candidateIds: candidates,
            chapterCount: incoming.totalEps);
        final added = selected
            .where((index) =>
                (statuses[index] ?? ChapterDownloadStatus.available) ==
                ChapterDownloadStatus.available)
            .toList();
        if (added.isEmpty) {
          return const Res<bool>(true,
              subData: DownloadEnqueueReceipt(DownloadEnqueueStatus.existing));
        }
        final existing = _tasks[incoming.id];
        if (existing != null &&
            identical(_activeTask, existing) &&
            existing.cancelled) {
          return const Res<bool>.error('任务正在结束，请稍后重试');
        }
        final task =
            existing != null && !existing.cancelled && !existing.completed
                ? existing
                : incoming;
        if (identical(task, existing)) {
          final oldIds = _chapterStableIds(task);
          final newIds = _chapterStableIds(incoming);
          if (newIds.length < oldIds.length ||
              List.generate(oldIds.length, (i) => i)
                  .any((i) => oldIds[i] != newIds[i])) {
            return const Res<bool>.error('源站章节顺序已变化，请结束旧任务后重试',
                errorCode: ResErrorCode.invalidArgument);
          }
        }
        final oldSelection = task.chapterIndexes;
        final oldTotal = task.totalEps;
        final oldComic = task._comic;
        final oldJm = task._jmInfo;
        final oldKomiic = task._komiicInfo;
        final oldJsDetail = task._jsDetail;
        final oldJsSourceName = task._jsSourceName;
        final oldJsCoverHeaders = task._jsCoverHeaders;
        if (identical(task, existing)) {
          task.chapterIndexes = {...task.requestedChapters, ...added}.toList()
            ..sort();
          task._comic = incoming._comic;
          task._jmInfo = incoming._jmInfo;
          task._komiicInfo = incoming._komiicInfo;
          // 补充下载章节时刷新作品快照：源可能已更新标题/新增章节，
          // 与上面三种来源的载体替换同一语义。
          task._jsDetail = incoming._jsDetail;
          task._jsSourceName = incoming._jsSourceName;
          // 新快照可能换了封面（改封面后首次入队仍用旧头就会破图），头一起刷新。
          task._jsCoverHeaders = incoming._jsCoverHeaders;
          task.totalEps = incoming.totalEps;
        } else {
          task.chapterIndexes = added;
          task.paused = _globalPaused;
          _tasks[task.id] = task;
        }
        try {
          await _saveQueue(requireSuccess: true);
        } catch (error) {
          if (identical(task, existing)) {
            task.chapterIndexes = oldSelection;
            task.totalEps = oldTotal;
            task._comic = oldComic;
            task._jmInfo = oldJm;
            task._komiicInfo = oldKomiic;
            task._jsDetail = oldJsDetail;
            task._jsSourceName = oldJsSourceName;
            task._jsCoverHeaders = oldJsCoverHeaders;
          } else if (identical(_tasks[task.id], task)) {
            if (existing == null) {
              _tasks.remove(task.id);
            } else {
              _tasks[task.id] = existing;
            }
          }
          rethrow;
        }
        _notify();
        _scheduleNext();
        return Res<bool>(true,
            subData: DownloadEnqueueReceipt(
                identical(task, existing)
                    ? DownloadEnqueueStatus.supplemented
                    : DownloadEnqueueStatus.added,
                added: added.length,
                skipped: selected.length - added.length));
      } on FormatException catch (error) {
        return Res<bool>.error(error.message,
            errorCode: ResErrorCode.invalidArgument);
      } catch (error) {
        return Res<bool>.error('章节入队失败：$error');
      }
    });
    _chapterEnqueueTail = next.then((_) {});
    return next;
  }

  Future<Res<bool>> enqueuePicacg(PicacgComicItem comic,
          {List<int>? chapterIndexes}) =>
      _enqueueChapters(
          OnlineDownloadTask.picacg(comic: comic)..totalEps = comic.eps.length,
          chapterIndexes,
          [comic.id, 'picacg${comic.id}']);

  List<String> _chapterStableIds(OnlineDownloadTask task) => task.isDeclarative
      ? task._declarativeDetail!.chapters.keys.toList()
      : task.isJsSource
          ? task.jsDetail.chapters.keys.toList()
          : task.sourceKey == 'jm'
              ? (task._jmInfo!.chapterIds.isEmpty
                  ? [task._jmInfo!.id]
                  : task._jmInfo!.chapterIds)
              : task.sourceKey == 'Komiic'
                  ? task.komiicInfo.chapters
                      .map((chapter) => chapter.id)
                      .toList()
                  : task.comic.eps;

  Future<Res<bool>> enqueueJm(JmComicInfo info, {List<int>? chapterIndexes}) =>
      _enqueueChapters(
          OnlineDownloadTask.jm(jmInfo: info)
            ..totalEps = math.max(1, info.series.length),
          chapterIndexes,
          ['jm${info.id}']);

  /// 入队一个 ehentai 画廊（单画廊多图、无章节）。供 06 详情页下载按钮调用。
  ///
  /// 去重：同 [getGalleryId] 标识不重复入队。totalEps 恒为 1（无章节）。
  Future<Res<bool>> enqueueEhentai(Gallery gallery, [int type = 0]) async {
    final task = OnlineDownloadTask.ehentai(gallery: gallery)
      ..totalEps = 1
      ..totalPages = int.tryParse(gallery.maxPage) ?? 0
      ..downloadType = type;
    return _enqueueSingleGallery(task);
  }

  /// 入队一个 EH **磁力**下载任务（`downloadType=3`，83 实现，84 调用）。
  ///
  /// - 与逐页/归档共用 `taskId=getGalleryId(link)` 与 `_enqueueSingleGallery`
  ///   的去重/队列/调度；
  /// - `totalPages=100` 用百分比模拟（字节 0-90 / 解开 91-99 / 完成 100）；
  /// - `magnetUri` 只能由 80 的 [EhTorrentNetwork.magnetUriFor] 生成（三层白名单
  ///   的唯一地址入口），不接受外部字符串；
  /// - 缺少 infohash / 画廊身份直接返回错误，不落队列。
  Future<Res<bool>> enqueueEhentaiMagnet(
      Gallery gallery, EhTorrentInfo torrent) async {
    final hash = torrent.hash.trim();
    if (hash.isEmpty) {
      return Future.value(const Res.error('缺少种子 infohash'));
    }
    final identity = EhTorrentNetwork.parseGalleryIdentity(gallery.link);
    if (identity == null) {
      return Future.value(const Res.error('缺少画廊身份，无法创建磁力任务'));
    }
    final task = OnlineDownloadTask.ehentai(gallery: gallery)
      ..totalEps = 1
      ..totalPages = 100
      ..downloadType = 3
      ..torrentInfoHash = hash
      ..torrentName = torrent.name
      ..magnetUri = EhTorrentNetwork()
          .magnetUriFor(identity.gid, torrent.name, hash);
    return _enqueueSingleGallery(task);
  }

  Future<Res<bool>> enqueueEhentaiForBatch(Gallery gallery) async {
    await loadQueue(strict: true);
    final task = OnlineDownloadTask.ehentai(gallery: gallery)
      ..totalEps = 1
      ..totalPages = int.tryParse(gallery.maxPage) ?? 0;
    return _enqueueSingleGallery(task, completedCandidates: [task.taskId]);
  }

  /// 入队一个 nhentai 画廊（单画廊多图、无章节）。供详情页下载按钮调用。
  ///
  /// 去重：同 `nhentai{id}` 标识不重复入队。totalEps 恒为 1（无章节）；
  /// totalPages 先用详情页缩略图数预估，下载时以 getImages 实际数为准。
  Future<Res<bool>> enqueueNhentai(NhentaiComic comic) async {
    final task = OnlineDownloadTask.nhentai(nhentaiComic: comic)
      ..totalEps = 1
      ..totalPages = comic.thumbnails.length;
    return _enqueueSingleGallery(task);
  }

  Future<Res<bool>> enqueueNhentaiForBatch(NhentaiComic comic) async {
    await loadQueue(strict: true);
    final task = OnlineDownloadTask.nhentai(nhentaiComic: comic)
      ..totalEps = 1
      ..totalPages = comic.thumbnails.length;
    return _enqueueSingleGallery(task, completedCandidates: [task.taskId]);
  }

  Future<Res<bool>> _enqueueSingleGallery(OnlineDownloadTask task,
      {List<String>? completedCandidates}) {
    if (_downloadMigrationLocked) return _migrationEnqueueRejected();
    final mergeBlocked = _pixivMergeBlockedEnqueue(task);
    if (mergeBlocked != null) return Future<Res<bool>>.value(mergeBlocked);
    final next = _chapterEnqueueTail.then((_) async {
      if (_downloadMigrationLocked) {
        return const Res<bool>.error('下载目录迁移正在进行，请完成后再添加下载');
      }
      if (_tasks.containsKey(task.id)) {
        return const Res(true,
            subData: DownloadEnqueueReceipt(DownloadEnqueueStatus.existing));
      }
      if (completedCandidates != null &&
          await _hasDownloadedSingleWork(completedCandidates)) {
        return const Res(true,
            subData: DownloadEnqueueReceipt(DownloadEnqueueStatus.existing));
      }
      task.paused = _globalPaused;
      _tasks[task.id] = task;
      try {
        await _saveQueue(requireSuccess: true);
      } catch (_) {
        if (identical(_tasks[task.id], task)) _tasks.remove(task.id);
        _notify();
        return const Res<bool>.error('下载队列保存失败，请重试');
      }
      _notify();
      _scheduleNext();
      return const Res(true,
          subData: DownloadEnqueueReceipt(DownloadEnqueueStatus.added));
    });
    _chapterEnqueueTail = next.then((_) {});
    return next;
  }

  /// 入队一个 Pixiv 作品（**单本多图、无章节**）。供详情页下载按钮调用。
  ///
  /// 去重：同 `pixiv{illustId}` 标识不重复入队。totalEps 恒为 1；
  /// totalPages 先从详情页的 `pageCount` 预估，下载时以真实 pages 数为准。
  Future<Res<bool>> enqueuePixiv(PixivComicInfo comic, {PixivFolder? target}) {
    if (_downloadMigrationLocked) return _migrationEnqueueRejected();
    if (_pixivMergeActive) {
      // 目标未解析（默认当前根）时无法证明无关 → 按相关拒绝。
      final probe = OnlineDownloadTask.pixiv(pixivInfo: comic);
      if (target != null) probe.pixivTarget = target.toJson();
      final mergeBlocked = _pixivMergeBlockedEnqueue(probe);
      if (mergeBlocked != null) return Future<Res<bool>>.value(mergeBlocked);
    }
    // Library initialization writes metadata before a task is persisted, so it
    // belongs to the same drain barrier as chapter and gallery enqueue work.
    final next = _chapterEnqueueTail.then((_) async {
      if (_downloadMigrationLocked) return _migrationEnqueueRejected();
      return _enqueuePixiv(comic, target: target);
    });
    _chapterEnqueueTail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<Res<bool>> enqueuePixivForBatch(PixivComicInfo comic) async {
    await loadQueue(strict: true);
    if (_downloadMigrationLocked) return _migrationEnqueueRejected();
    if (_pixivMergeActive) {
      return const Res<bool>.error(
          'Pixiv 库正在合并，请先完成或停止合并后再添加相关下载');
    }
    final next = _chapterEnqueueTail.then((_) async {
      if (_downloadMigrationLocked) return _migrationEnqueueRejected();
      return _enqueuePixiv(comic, checkTargetAlreadyPresent: true);
    });
    _chapterEnqueueTail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<Res<bool>> _migrationEnqueueRejected() =>
      Future.value(const Res<bool>.error('下载目录迁移正在进行，请完成后再添加下载'));

  Future<Res<bool>> _enqueuePixiv(PixivComicInfo comic,
      {PixivFolder? target, bool checkTargetAlreadyPresent = false}) async {
    final library = PixivLibrary(target?.root ?? effectivePixivDownloadRoot());
    await library.initialize();
    target ??= library.defaultFolder;
    final task = OnlineDownloadTask.pixiv(pixivInfo: comic)
      ..pixivTarget = target.toJson()
      ..pixivBaseName = renderPixivDirectoryName(
          template: appdata.settings[pixivDirNameTemplateSettingIndex],
          title: comic.title,
          author: comic.author,
          id: comic.id,
          pages: comic.pageCount,
          fallback: comic.id)
      ..paused = _globalPaused
      ..totalEps = 1
      ..totalPages = comic.pageCount;
    if (_tasks.values.any((t) =>
        t.sourceKey == 'pixiv' &&
        t.taskId == task.taskId &&
        !t.completed &&
        !t.cancelled &&
        t.pixivTarget?['libraryId'] == task.pixivTarget?['libraryId'] &&
        t.pixivTarget?['folderId'] == task.pixivTarget?['folderId'])) {
      return const Res(true,
          subData: DownloadEnqueueReceipt(DownloadEnqueueStatus.existing));
    }
    if (checkTargetAlreadyPresent &&
        _pixivRecordExists(library.find(target.id, task.taskId))) {
      return const Res(true,
          subData: DownloadEnqueueReceipt(DownloadEnqueueStatus.existing));
    }
    _tasks[task.id] = task;
    _notify();
    try {
      await _saveQueue(requireSuccess: true);
    } catch (_) {
      _tasks.remove(task.id);
      _notify();
      rethrow;
    }
    _scheduleNext();
    return const Res(true,
        subData: DownloadEnqueueReceipt(DownloadEnqueueStatus.added));
  }

  bool hasPixivFolderTasks(PixivFolder folder) => tasks.any((t) =>
      t.sourceKey == 'pixiv' &&
      !t.completed &&
      !t.cancelled &&
      t.pixivTarget?['libraryId'] == folder.libraryId &&
      t.pixivTarget?['folderId'] == folder.id);

  /// 入队一个 Komiic 作品（**有章节**）。供详情页下载按钮调用。
  ///
  /// 去重：同 `komiic{comicId}` 标识不重复入队。totalEps = 章节数；
  /// totalPages 逐章刷新（章节页数只能逐章查）。
  Future<Res<bool>> enqueueKomiic(KomiicComicInfo comic,
          {List<int>? chapterIndexes}) =>
      _enqueueChapters(
          OnlineDownloadTask.komiic(komiicInfo: comic)
            ..totalEps = comic.chapters.length,
          chapterIndexes,
          ['komiic${comic.id}', 'Komiic-${comic.id}']);

  Future<Res<bool>> enqueueDeclarative(
      DeclarativeRuntime runtime, DeclarativeDetail detail,
      {List<int>? chapterIndexes}) {
    if (!DeclarativeSources.isTaskCurrent(detail.sourceKey,
        runtime.installationId, runtime.definition.revision)) {
      return Future.value(const Res.error('源已停用、移除或修订已变更'));
    }
    return _enqueueChapters(
        OnlineDownloadTask.declarative(
            detail: detail,
            installationId: runtime.installationId,
            revision: runtime.definition.revision)
          ..totalEps = detail.chapters.length,
        chapterIndexes,
        [runtime.downloadId(detail.id)]);
  }

  /// JS 源作品在 `download` 表里的稳定记录 id。
  ///
  /// - 为什么不用裸 `comic.id`：不同 JS 源各有独立的 id 空间（`123` 这种 id 在
  ///   多个源里都可能存在），裸 id 会互相覆盖下载记录；而且 `JsReadingData`
  ///   原来的 `downloadId` 就是裸 id，与队列任务 id 对不上。
  /// - 为什么用哈希而不是 `js_<源key>_<comicId>` 拼接：源的 comic id 可能带
  ///   `/`、查询串乃至超长文本，这条 id 会进数据库主键与候选匹配列表，哈希成
  ///   固定 64 位十六进制最稳。与 `declarativeDownloadId` 是同一套做法。
  /// - **三处必须同形**：本函数、队列落库 id（`taskId`）、`JsReadingData.downloadId`。
  static String jsDownloadId(String prefixedSourceKey, String comicId) =>
      JsComicIdentity(prefixedSourceKey, comicId).downloadId;

  /// 供多选「准备下载计划」复用同一章节口径：单本 = ['全部']，多章 = 详情/落库同名。
  /// 与 [_jsChapterNames] 同源，不另写规则。
  static List<String> jsDownloadChapterNames(JsComicDetail detail) =>
      List<String>.unmodifiable(_jsChapterNames(detail));

  /// JS 运行时现在能否入队下载；不能则返回用户可见原因（null = 可以）。
  ///
  /// 判据与文案与 [enqueueJsSource] 入队前的校验完全一致；多选准备计划阶段也
  /// 用它，避免「先让用户选中、点下载才失败」。顺序即 `enqueueJsSource` 原来的
  /// 三段校验顺序：安装索引 → 是否停用 → `comic.loadEp` 能力探测（引擎已释放时
  /// `hasPath` 抛错，归为专用文案）。
  static String? jsSourceDownloadBlockedReason(JsSourceRuntime runtime) {
    if (JsSources.index[runtime.jsKey] == null) {
      return 'JS 源未安装或已移除';
    }
    final source = ComicSource.find(runtime.prefixedSourceKey);
    if (source != null && !source.isEnabled) {
      return 'JS 源已停用，请先在来源设置里启用';
    }
    try {
      if (!runtime.host.hasPath('__jsSource', 'comic.loadEp')) {
        return '该源没有章节图片接口（comic.loadEp），无法下载';
      }
    } catch (_) {
      // 引擎已释放（如页面长驻后源被卸载）：让用户重开详情页比抛未处理异常好。
      return 'JS 源引擎已释放，请重开详情页后重试';
    }
    return null;
  }

  /// 入队一个 JS 源作品（**有章节**，形态与声明式源一致）。
  ///
  /// 入队前校验三件事，任何一件不满足都不落队列（判据集中在
  /// [jsSourceDownloadBlockedReason]，多选准备阶段复用同一入口）：
  /// 1. 源仍在安装索引里（卸载后队列里的旧任务不重启）；
  /// 2. 源未被停用（停用的源下载必然失败，提前给明确反馈）；
  /// 3. 源实现了 `comic.loadEp`（没有它连第一章图片列表都拿不到）。
  ///
  /// 第 3 条为什么不用「先入队、失败再说」：`JsSourceRuntime.chapterImages` 对
  /// 「没有该方法」和「解析失败」都返回空列表，入队后只会得到一条
  /// 「第1章没有图片」的失败任务，用户无法区分是源不支持还是网络问题。
  Future<Res<bool>> enqueueJsSource(
      JsSourceRuntime runtime, JsComicDetail detail,
      {List<int>? chapterIndexes}) async {
    final blocked = jsSourceDownloadBlockedReason(runtime);
    if (blocked != null) return Res.error(blocked);
    // 封面请求头预取：失败不影响下载（封面的失败值只是队列页破图）。
    var coverHeaders = const <String, String>{};
    if (detail.cover.isNotEmpty) {
      try {
        final config = await runtime.imageConfig(
          detail.cover,
          comicId: detail.id,
          chapterId: detail.chapters.isEmpty ? '' : detail.chapters.keys.first,
        );
        if (config?.headers != null && config!.headers!.isNotEmpty) {
          coverHeaders = config.headers!;
        }
      } catch (_) {
        // 与上面的能力探测同口径：封面是装饰，不阻断入队。
      }
    }
    return _enqueueJs(
        detail: detail,
        sourceKey: runtime.prefixedSourceKey,
        sourceName: runtime.record.name,
        coverHeaders: coverHeaders,
        chapterIndexes: chapterIndexes);
  }

  /// [_enqueueJs] 的测试入口：跳过「源运行时」能力探测，其余（校验、队列、
  /// 执行、落库）全部走真实链路。
  @visibleForTesting
  Future<Res<bool>> enqueueJsSourceForTesting(
    JsComicDetail detail, {
    required String sourceKey,
    required String sourceName,
    Map<String, String> coverHeaders = const <String, String>{},
    List<int>? chapterIndexes,
  }) =>
      _enqueueJs(
          detail: detail,
          sourceKey: sourceKey,
          sourceName: sourceName,
          coverHeaders: coverHeaders,
          chapterIndexes: chapterIndexes);

  Future<Res<bool>> _enqueueJs({
    required JsComicDetail detail,
    required String sourceKey,
    required String sourceName,
    Map<String, String> coverHeaders = const <String, String>{},
    List<int>? chapterIndexes,
  }) {
    // 单本漫画（`chapters` 为空）**不是**「没有可下载内容」，而是只有一章：
    // `totalEps` 按 1 计、那一章的 chapterId 是空串（见 `_jsChapterIdAt`）。
    // 旧的「空章节直接拒绝」判据会把合法作品挡在门外（用户看到「该作品没有
    // 可下载的章节」），现已移除；真正的失败（源没实现 `comic.loadEp` /
    // 源返回空页列表）在 `enqueueJsSource` 与 `_runChapterTask` 里各自报错。
    return _enqueueChapters(
        OnlineDownloadTask.jsSource(
            detail: detail, sourceKey: sourceKey, sourceName: sourceName)
          ..totalEps = _jsEffectiveChapterCount(detail)
          .._jsCoverHeaders = coverHeaders,
        chapterIndexes,
        [jsDownloadId(sourceKey, detail.id)]);
  }

  /// 找队列里第一个待下载的任务启动（若已有任务在跑则跳过）
  void _scheduleNext() {
    if (_running || _downloadMigrationLocked) return;
    if (!_networkAvailable) {
      _notify();
      return;
    }
    for (final task in _tasks.values) {
      if (!task.completed &&
          !task.cancelled &&
          _sourceEnabled(task.sourceKey) &&
          !task.paused &&
          task.error == null &&
          // 磁力任务在「取消 → 收尾 → 下一轮」的窗口里，运行标志已复位而
          // cancelled 仍未清除；这里必须挡掉，否则会白跑一轮（见
          // OnlineDownloadTask.acceptForMagnetResume）。
          !task.pendingMagnetCancel) {
        // 合并 admission/hold/journal 期间只拦相关任务；无关普通任务照常。
        if (_pixivMergeActive && _isPixivMergeRelevantTask(task)) continue;
        task.waitingForNetwork = false;
        _activeTask = task;
        // Install the drain signal before the runner can notify listeners.
        final finished = Completer<void>();
        _activeRun = finished.future;
        unawaited(_runTask(task).whenComplete(finished.complete));
        return;
      }
    }
  }

  Future<void> _runTask(OnlineDownloadTask task) async {
    // 防御：_scheduleNext 已在合并期间跳过相关任务；即使被其他路径直接
    // 调用也不能在 hold/journal 下启动。只释放调度槽，不改任务状态。
    if (_pixivMergeActive && _isPixivMergeRelevantTask(task)) {
      if (identical(_activeTask, task)) _activeTask = null;
      _running = false;
      _scheduleNext();
      return;
    }
    // JM 任务进入真正的下载执行窗口：抬高重组调度器的「下载活跃」预算上限，
    // 避免阅读侧临时多开的那一路把下载的新页挤出预算；收尾在 `finally` 里置回。
    // 必须 try/finally 包住：声明式源分支可能提前 return、各分支都可能抛。
    final jmSource = task.sourceKey == 'jm';
    if (jmSource) JmRecombine.setDownloadActive(true);
    try {
      if (task.isDeclarative) {
        if (!DeclarativeSources.isTaskCurrent(task.sourceKey,
            task._installationId!, task._definitionRevision!)) {
          task.paused = true;
          task.error = '源未安装、停用或修订不一致；进度已保留';
          _notify();
          return;
        }
        await _runChapterTask(task);
      } else if (task.isJsSource) {
        if (!_jsTaskSourceCurrent(task)) {
          task.paused = true;
          task.error = '源未安装或已停用；进度已保留';
          _notify();
          return;
        }
        await _runJsTask(task);
      } else if (task.sourceKey == 'jm') {
        await _runJmTask(task);
      } else if (task.sourceKey == 'ehentai') {
        await _runEhentaiTask(task);
      } else if (task.sourceKey == 'nhentai') {
        await _runNhentaiTask(task);
      } else if (task.sourceKey == 'pixiv') {
        await _runPixivTask(task);
      } else if (task.sourceKey == 'Komiic') {
        await _runKomiicTask(task);
      } else if (task.sourceKey == 'picacg') {
        await _runPicacgTask(task);
      } else {
        task.paused = true;
        task.error = '未知下载来源，任务已保留';
        _notify();
      }
    } finally {
      if (jmSource) JmRecombine.setDownloadActive(false);
    }
  }

  Future<void> _runPicacgTask(OnlineDownloadTask task) => _runChapterTask(task);

  Future<void> _runJmTask(OnlineDownloadTask task) => _runChapterTask(task);

  /// JS 源任务是否仍可执行：源仍在安装索引里，且没有被停用。
  ///
  /// 判据参考 `DeclarativeSources.isTaskCurrent`，但 JS 源没有
  /// `installationId` / `revision`：源 key 就是唯一安装身份（同 key 重装＝升级，
  /// 升级后队列任务继续按**入队时的章节快照**续传；章节 id 失效时该章会报
  /// 「没有图片」，进度与已下载章节都保留）。
  bool _jsTaskSourceCurrent(OnlineDownloadTask task) {
    final jsKey = jsKeyOfSourceKey(task.sourceKey);
    if (jsKey == null || JsSources.index[jsKey] == null) return false;
    // 来源注册表尚未装载（如单元测试）时与 `_sourceEnabled` 同口径放行。
    return ComicSource.find(task.sourceKey)?.isEnabled ?? true;
  }

  /// JS 源执行体。
  ///
  /// 复用 [_runChapterTask] 的全部章节语义（章节子集、页游标、断点续传、
  /// 逐章落库、取消/暂停代际、失败文案）：JS 源与声明式源同形态 —— 有序章节 +
  /// 每章一组图片 URL。单独留一个方法而不是直接在 `_runTask` 里调
  /// `_runChapterTask`，与 [_runJmTask] / `_runKomiicTask` 的既有写法一致，
  /// 将来 JS 源需要独占行为（如源级限流）时有落点。
  Future<void> _runJsTask(OnlineDownloadTask task) => _runChapterTask(task);

  Future<Res<List<String>>> _loadChapter(OnlineDownloadTask task, int index) {
    if (task.isDeclarative) {
      return (() async {
        if (!DeclarativeSources.isTaskCurrent(
            task.sourceKey, task._installationId!, task._definitionRevision!)) {
          return const Res<List<String>>.error('声明式源身份或修订不一致');
        }
        try {
          return Res(await DeclarativeSources.runtimes[task.sourceKey]!.images(
              task._declarativeDetail!.id,
              task._declarativeDetail!.chapters.keys.elementAt(index)));
        } catch (_) {
          return const Res<List<String>>.error('声明式章节解析失败');
        }
      })();
    }
    final source = task.sourceKey.toLowerCase();
    final comicId = task.isJsSource
        ? task.jsDetail.id
        : task.sourceKey == 'jm'
            ? task._jmInfo!.id
            : task.sourceKey == 'Komiic'
                ? task.komiicInfo.id
                : task.comic.id;
    final chapterId = task.isJsSource
        // JS 源的章节 id 是源给的任意字符串（如 `9832`），**不是**序号：
        // 必须按入队快照的章节顺序取 key，与阅读器 `loadEpNetwork` 同一基准
        // （单本漫画取到空串 = 整本，见 `_jsChapterIdAt`）。
        ? _jsChapterIdAt(task.jsDetail, index)
        : task.sourceKey == 'jm'
            ? (task._jmInfo!.chapterIds.isEmpty
                ? task._jmInfo!.id
                : task._jmInfo!.chapterIds[index])
            : task.sourceKey == 'Komiic'
                ? task.komiicInfo.chapters[index].id
                : '${index + 1}';
    // 测试注入优先于任何真实网络：JS 源也走这条离线链路。
    if (_chapterLoader != null) {
      return _chapterLoader!(source, comicId, index, chapterId);
    }
    if (task.isJsSource) return _loadJsChapter(task, index);
    return task.sourceKey == 'jm'
        ? JmNetwork().getChapter(chapterId)
        : task.sourceKey == 'Komiic'
            ? KomiicNetwork().getImages(chapterId)
            : PicacgNetwork().getComicContent(comicId, index + 1);
  }

  /// 取 JS 源某一章的图片 URL 列表。
  ///
  /// 空列表在 [_runChapterTask] 里会被判成「第 N 章没有图片」；这里不把
  /// `chapterImages` 的空返回当错误再包一层，避免把「源没返回图片」和
  /// 「运行时不可用」混成同一条文案。
  ///
  /// **单本漫画（无章节）走这里时 `index` 恒为 0、chapterId 为空串**：
  /// `comic.loadEp(comicId, '')` 由源退化成整本（见 `_jsChapterIdAt`）。
  /// 这正是旧代码的缺陷点 —— 旧的 `index >= chapters.length` 判据把单本的
  /// 第 0 章判成「超出范围」，下载永远失败。
  Future<Res<List<String>>> _loadJsChapter(
      OnlineDownloadTask task, int index) async {
    final outcome = await _jsRuntimeFor(task);
    final runtime = outcome.runtimeOrNull;
    if (runtime == null) {
      // 不再统一说「未安装或引擎初始化失败」：这句话把三种真相（没装 / 引擎跑不了
      // 这个源 / 这次没建起来）糊成一句，用户既不知道能不能重试，也不知道该干什么。
      return Res<List<String>>.error(
          '${jsRuntimeFailureMessage(outcome)}（无法下载该章节）');
    }
    final detail = task.jsDetail;
    // 章节序号必须是 [0, 有效章节数) 之间：单本的有效章节数是 1（第 0 章 = 整本），
    // 多章仍是 1..N。真越界（旧快照/脏队列）照旧报错，不放行到源。
    final chapterCount = _jsEffectiveChapterCount(detail);
    if (index < 0 || index >= chapterCount) {
      return const Res<List<String>>.error('JS 源章节序号超出范围');
    }
    try {
      return Res(await runtime.chapterImages(
          detail.id, _jsChapterIdAt(detail, index)));
    } catch (_) {
      return const Res<List<String>>.error('JS 源章节图片解析失败');
    }
  }

  /// 取 JS 源运行时，并按任务缓存（见 [OnlineDownloadTask._jsRuntime]）。
  ///
  /// 缓存要校验 `host.isInitialized`：`JsSources.remove` 会 dispose 运行时，
  /// 同一 key 重装后旧实例已不可用；只按「缓存非空」复用会让续传一直撞在
  /// 「引擎尚未初始化」上，直到任务被重建。
  ///
  /// 返回 [JsRuntimeOutcome] 而不是 `JsSourceRuntime?`：调用方失败时要给出**病因**
  /// （没装 / 引擎跑不了这个源 / 这次没建起来），返回 null 只能让每个调用点各编
  /// 一句「未安装或引擎初始化失败」。缓存命中时按 [JsRuntimeReady] 包装。
  Future<JsRuntimeOutcome> _jsRuntimeFor(OnlineDownloadTask task) async {
    final cached = task._jsRuntime;
    if (cached != null && cached.host.isInitialized) {
      return JsRuntimeReady(cached);
    }
    final jsKey = jsKeyOfSourceKey(task.sourceKey);
    if (jsKey == null) {
      return const JsRuntimeUnavailable('该下载任务不是 JS 源');
    }
    final outcome = await acquireJsRuntime(jsKey);
    task._jsRuntime = outcome.runtimeOrNull;
    return outcome;
  }

  List<String> _chapterNames(OnlineDownloadTask task) => task.isDeclarative
      ? task._declarativeDetail!.chapters.values.toList()
      : task.isJsSource
          // 长度必须等于有效章节数（单本 = 1）：`_runChapterTask` 用
          // `_chapterNames(task)[index]` 取当前章节名，空列表会让单本在第 0 章
          // 直接抛 RangeError（旧的第二个崩溃点）。
          ? _jsChapterNames(task.jsDetail)
          : List.generate(
              task.totalEps,
              (index) => task.sourceKey == 'jm'
                  ? (index < task._jmInfo!.epNames.length
                      ? task._jmInfo!.epNames[index]
                      : '第${index + 1}章')
                  : task.sourceKey == 'Komiic'
                      ? task.komiicInfo.chapters[index].displayName
                      : task.comic.eps[index]);

  Future<void> _writeChapterPage(
      OnlineDownloadTask task, int index, String url, String basePath,
      {bool cover = false}) async {
    _throwIfCancelled(task);
    final source = task.sourceKey.toLowerCase();
    final headers = <String, String>{};
    String chapterId = '';
    if (source == 'jm') {
      chapterId = cover || task._jmInfo!.chapterIds.isEmpty
          ? task._jmInfo!.id
          : task._jmInfo!.chapterIds[index];
      headers.addAll(getJmImgHeaders());
    } else if (source == 'komiic') {
      final comic = task.komiicInfo;
      final token = _chapterFileWriter == null ? KomiicNetwork().token : '';
      headers.addAll({
        'User-Agent': KomiicNetwork.komiicUA,
        if (token.isNotEmpty) 'Authorization': 'Bearer $token',
        'Referer': cover
            ? 'https://komiic.com/'
            : 'https://komiic.com/comic/${comic.id}/chapter/${comic.chapters[index].id}/images/all',
      });
    }
    final file = File('$basePath${_imageExtension(url)}');
    if (task.isJsSource) {
      // JS 源必须在覆盖 `_downloadCover` 之前分走：封面同样要过源的
      // `comic.onImageLoad`（防盗链 headers），裸 HTTP 会 403。
      await _writeJsImage(task, url, file, index: index, cover: cover);
    } else if (cover && _chapterFileWriter == null) {
      await _downloadCover(task, url, file, headers: headers);
    } else if (task.isDeclarative) {
      if (await file.exists() && await file.length() > 0) return;
      if (!DeclarativeSources.isTaskCurrent(
          task.sourceKey, task._installationId!, task._definitionRevision!)) {
        throw StateError('源身份或修订已变更');
      }
      final abort = StreamImageAbortSignal();
      task._imageAborts.add(abort);
      try {
        final response = await DeclarativeSources
            .runtimes[task.sourceKey]!.transport
            .image(url, abortSignal: abort);
        try {
          await writeDownloadStreamFile(
              target: file,
              stream: response.stream,
              expectedLength: response.expectedTotalBytes,
              onChunk: task.onData,
              checkCancelled: () => _throwIfCancelled(task));
        } finally {
          await response.cancel?.call();
        }
      } finally {
        abort.abort();
        task._imageAborts.remove(abort);
      }
    } else if (_chapterFileWriter != null) {
      if (await file.exists() && await file.length() > 0) return;
      await file.parent.create(recursive: true);
      await _chapterFileWriter!(source, url, file, headers);
    } else if (source == 'jm') {
      final pictureName = Uri.parse(url)
          .pathSegments
          .last
          .replaceFirst(RegExp(r'\.[^.]+$'), '');
      await _downloadJmFile(task, url, basePath,
          chapterId: chapterId,
          pictureName: cover ? 'cover' : pictureName,
          originalExtension: _imageExtension(url),
          allowRecombine: !cover);
    } else {
      await _downloadFile(task, url, file,
          headers: headers.isEmpty ? null : headers);
    }
    _throwIfCancelled(task);
  }

  /// 写一张 JS 源图片（封面或内页）到 [file]。
  ///
  /// 三条不能变的口径：
  /// 1. **必须走 `runtime.loadImageBytes`**：源会用 `comic.onImageLoad` 给出防盗链
  ///    headers（常见是 Referer），裸 HTTP 会 403；同时它还会执行源的
  ///    `ImageLoadingConfig.url` 改写与 `modifyImage` 还原。
  /// 2. **按「同页任意扩展名」判重**：JS 图的 URL 扩展名不稳定（同一页两次请求
  ///    可能分别拿到 `.jpg` / `.webp`，甚至没有扩展名）。只按当前 URL 的扩展名
  ///    判重，断点续传会给同一页写出两份文件，阅读器里出现重复页。
  /// 3. **先写 `.part` 再改名**：字节是整张图一次性返回的，进程中途被杀会留下半
  ///    张图；半截图如果位于最终文件名上会被续传当成「已完成」。`.part` 不匹配
  ///    `_inspectChapterFiles` 的页文件正则，续传会重下。
  Future<void> _writeJsImage(
    OnlineDownloadTask task,
    String url,
    File file, {
    required int index,
    required bool cover,
  }) async {
    if (cover) {
      if (await file.exists() && await file.length() > 0) return;
    } else {
      final page = int.tryParse(p.basenameWithoutExtension(file.path));
      if (page != null && await _chapterNumberExists(file.parent, page)) return;
    }
    // 测试注入：与其它源共用 `chapterFileWriter` 离线链路。
    if (_chapterFileWriter != null) {
      await file.parent.create(recursive: true);
      await _chapterFileWriter!(
          task.sourceKey.toLowerCase(), url, file, const <String, String>{});
      return;
    }
    final outcome = await _jsRuntimeFor(task);
    final runtime = outcome.runtimeOrNull;
    if (runtime == null) throw StateError(jsRuntimeFailureMessage(outcome));
    final detail = task.jsDetail;
    // 封面的 `onImageLoad` 也吃 chapterId：取第一话作为上下文（多数源只用它拼
    // Referer，不会因为不是内页就拒绝）。单本没有章节 → 空串（整本上下文）。
    // 内页按 0-based 章号取 id；单本同样落到空串（见 `_jsChapterIdAt`）。
    final chapterId = _jsChapterIdAt(detail, cover ? 0 : index);
    _throwIfCancelled(task);
    // 取消/暂停不能中断宿主请求本身（JS 侧接口没有 CancelToken），但可以立即
    // 停止等待：completer 由 `OnlineDownloadTask._interruptJsLoads` 触发。
    final interrupt = Completer<void>();
    task._registerJsLoadInterrupt(interrupt);
    final Uint8List? bytes;
    try {
      final loaded = runtime.loadImageBytes(url,
          comicId: detail.id, chapterId: chapterId);
      bytes = await Future.any<Uint8List?>(
          [loaded, interrupt.future.then<Uint8List?>((_) => null)]);
    } finally {
      task._unregisterJsLoadInterrupt(interrupt);
    }
    // 被中断 → 走统一的中断异常，由 `_runChapterTask` 的代际/暂停判定收尾。
    if (bytes == null) throw const _OnlineDownloadCancelled();
    if (bytes.isEmpty) throw StateError('JS 源返回了空图片：$url');
    _throwIfCancelled(task);
    task.onData(bytes.length);
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.part');
    try {
      await temp.writeAsBytes(bytes, flush: true);
      await temp.rename(file.path);
    } catch (_) {
      // 失败时不要把半截图留成 `.part` 垃圾（rename 成功时它已不存在）。
      try {
        if (await temp.exists()) await temp.delete();
      } catch (_) {
        // 清理失败不影响原始错误上抛。
      }
      rethrow;
    }
  }

  DownloadedItem _chapterItem(OnlineDownloadTask task, Directory root) {
    final completed =
        {...task._chapterPreserved, ...task.completedChapters}.toList()..sort();
    final names = _chapterNames(task);
    if (task.isDeclarative) {
      final comic = task._declarativeDetail!;
      return CustomDownloadedItem(
          id: task.chapterRecordId ?? task.taskId,
          name: comic.title,
          installationId: task._installationId,
          subTitle: comic.subTitle,
          tags: comic.tags,
          sourceKey: comic.sourceKey,
          sourceName:
              DeclarativeSources.runtimes[comic.sourceKey]?.definition.name ??
                  comic.sourceKey,
          cover: comic.cover,
          comicId: comic.id,
          chapters: {
            for (var i = 0; i < names.length; i++) '${i + 1}': names[i]
          },
          downloadedEps: completed,
          comicSize: _chapterSizeMb(task));
    }
    if (task.isJsSource) {
      final comic = task.jsDetail;
      return CustomDownloadedItem(
          // id 用 `chapterRecordId ?? taskId`：两者在 JS 源里同形（都是
          // `js_<哈希>`），恢复队列后沿用库里已有的记录 id，避免同一作品在
          // `download` 表里出现两条记录（列表里会看到两个重复条目）。
          id: task.chapterRecordId ?? task.taskId,
          name: task.taskTitle,
          subTitle: comic.subTitle,
          tags: comic.tags,
          // sourceKey 必须是**带 `custom_js_` 前缀**的形态：已下载记录的封面
          // 归属（`CoverIdentity.fromSource`）、`local_detail_recommendation`
          // 的来源展示、`customDownloadedFavoriteType` 的收藏类型都按它判定。
          // `CustomDownloadedItem.installationId` 留空：JS 源一个 key 只有一份
          // 安装，没有「同 key 多安装实例」的概念，带上安装时间反而会在重装源
          // 后把同一作品拆成两个封面身份。
          sourceKey: task.sourceKey,
          sourceName: task._jsSourceName ?? task.sourceKey,
          cover: comic.cover,
          comicId: comic.id,
          // 120 号计划：JS 本地详情页「上传者」行的数据来源；详情未给 → 空串。
          uploader: comic.uploader ?? '',
          chapters: {
            for (var i = 0; i < names.length; i++) '${i + 1}': names[i]
          },
          downloadedEps: completed,
          comicSize: _chapterSizeMb(task));
    }
    if (task.sourceKey == 'jm') {
      final info = task._jmInfo!;
      return DownloadedJmComic(
          comicId: info.id,
          name: info.title,
          author: info.authors.join(', '),
          size: _chapterSizeMb(task),
          downloadedChapters: completed,
          epNames: names,
          tagList: info.tags,
          works: info.works,
          actors: info.actors);
    }
    if (task.sourceKey == 'Komiic') {
      final comic = task.komiicInfo;
      return CustomDownloadedItem(
          id: task.chapterRecordId ?? task.id,
          name: comic.title,
          subTitle: comic.authors.join(', '),
          tags: comic.tags,
          sourceKey: 'Komiic',
          sourceName: 'Komiic',
          cover: comic.coverUrl,
          comicId: comic.id,
          chapters: {
            for (var i = 0; i < names.length; i++) '${i + 1}': names[i]
          },
          downloadedEps: completed,
          comicSize: _chapterSizeMb(task));
    }
    final comic = task.comic;
    return DownloadedComic(
        comicId: task.chapterRecordId ?? task.id,
        title: comic.title,
        author: comic.author,
        description: comic.description,
        thumbUrl: comic.cover,
        chapters: names,
        downloadedChapters: completed,
        size: _chapterSizeMb(task),
        tagList: comic.tags,
        sourceTime: comic.updatedAt);
  }

  double _chapterSizeMb(OnlineDownloadTask task) {
    final known =
        task._chapterBytes.values.fold(0, (sum, value) => sum + value);
    // Old DB size is retained until its chapters have been migrated. New
    // checkpoints count only the chapter just checked, never walk the book.
    final hasUnknownSize = task._chapterPreserved
        .any((index) => !task._chapterBytes.containsKey(index));
    return (hasUnknownSize
            ? math.max(
                task._chapterLegacySizeBytes, known + task._chapterCoverBytes)
            : known + task._chapterCoverBytes) /
        1024 /
        1024;
  }

  Future<void> _commitChapter(
      OnlineDownloadTask task, Directory root, int index, int bytes) async {
    final elapsed = Stopwatch()..start();
    void trace(String phase) => LogManager.addLog(
        LogLevel.info,
        'OnlineDownloadCompletion',
        'task=${task.id} chapter=${index + 1} phase=$phase bytes=$bytes '
            'elapsedMs=${elapsed.elapsedMilliseconds}');
    trace('files_verified');
    final committed = Completer<void>();
    task._chapterCommitDone = committed;
    final oldCursor = task._chapterResumeIndex;
    final oldBytes = task._chapterBytes[index];
    final wasVerified = task._chapterVerified.contains(index);
    final wasPreserved = task._chapterPreserved.contains(index);
    final wasPending = task._chapterVerificationPending.contains(index);
    final oldRevision = task._chapterCommitRevisions[index];
    var recordCommitted = false;
    var localDataNotified = false;
    task.completedChapters.add(index);
    task._chapterPreserved.add(index);
    task._chapterBytes[index] = bytes;
    try {
      await _persistChapter(task, root);
      recordCommitted = true;
      trace('record_committed');
      // Other lifecycle saves may run while the DB write awaits. They can
      // serialize only the old verified set until this chapter's DB succeeds.
      task._chapterVerified.add(index);
      task._chapterVerificationPending.remove(index);
      task._chapterCommitRevisions[index] = ++task._chapterRevision;
      final pending = task.requestedChapters
          .where((chapter) => !task._chapterVerified.contains(chapter))
          .toList();
      task._chapterResumeIndex = pending.isEmpty ? null : pending.first;
      await _saveQueue(requireSuccess: true);
      trace('queue_committed');
      ImageBackgroundNotifications.committed(p.join(root.path, '${index + 1}'));
      final coverIdentity = task.coverIdentity;
      // Publish each committed chapter to local-data listeners; task status uses
      // the download manager's version notifier.
      App.notifyLocalDataChanged(
        refreshApp: false,
        coverIdentity: coverIdentity,
      );
      localDataNotified = true;
    } catch (_) {
      trace('commit_failed');
      if (!wasVerified) {
        task._chapterVerified.remove(index);
        task.completedChapters.remove(index);
      }
      if (!wasPreserved) task._chapterPreserved.remove(index);
      if (wasPending) task._chapterVerificationPending.add(index);
      if (oldBytes == null) {
        task._chapterBytes.remove(index);
      } else {
        task._chapterBytes[index] = oldBytes;
      }
      task._chapterResumeIndex = oldCursor;
      if (oldRevision == null) {
        task._chapterCommitRevisions.remove(index);
      } else {
        task._chapterCommitRevisions[index] = oldRevision;
      }
      if (recordCommitted && !localDataNotified) {
        final coverIdentity = task.coverIdentity;
        ImageBackgroundNotifications.committed(
            p.join(root.path, '${index + 1}'));
        App.notifyLocalDataChanged(
          refreshApp: false,
          coverIdentity: coverIdentity,
        );
      }
      rethrow;
    } finally {
      if (identical(task._chapterCommitDone, committed)) {
        task._chapterCommitDone = null;
      }
      committed.complete();
    }
  }

  Future<void> _persistChapter(OnlineDownloadTask task, Directory root) async {
    final item = _chapterItem(task, root)
      ..directory = task.chapterDirectory
      ..time = DateTime.now();
    await _upsertDownloadRecord(
        rootPath: task.chapterRoot!,
        item: item,
        directory: task.chapterDirectory!,
        chapterPageCounts: task.chapterPageCounts,
        chapterPageBytes: task._chapterBytes);
  }

  Future<void> _runChapterTask(OnlineDownloadTask task) async {
    if (_running) return;
    _running = true;
    task.startSpeedTimer(_notify);
    _notify();
    final runGeneration = task.chapterCancellationGeneration;
    // 003：本次运行的暂停凭据快照（见 _shouldCancelAfterInterrupt）。
    final runPauseEpoch = task.pauseEpoch;
    void checkRun() {
      _throwIfCancelled(task);
      if (runGeneration != task.chapterCancellationGeneration) {
        throw const _OnlineDownloadCancelled();
      }
    }

    try {
      final source = task.sourceKey.toLowerCase();
      final candidates = [
        task.taskId,
        if (source == 'picacg') 'picacg${task.comic.id}',
        if (source == 'komiic') 'Komiic-${task.komiicInfo.id}'
      ];
      if (!task._chapterResumeInitialized) {
        final isLegacyResume = task.currentEp > 0;
        final records = await _chapterRecords(source, candidates, task.totalEps,
            verifyFiles: !isLegacyResume);
        _ChapterRecord? record;
        for (final candidate in records) {
          if (candidate.root == task.chapterRoot &&
              candidate.directory == task.chapterDirectory) {
            record = candidate;
            break;
          }
        }
        record ??= records.isEmpty ? null : records.first;
        // Only merge completion from this exact path, not another download root.
        task._chapterPreserved.addAll(record?.completed ?? const <int>{});
        task.chapterPageCounts.addAll(record?.pageCounts ?? const <int, int>{});
        task._chapterBytes.addAll(record?.pageBytes ?? const <int, int>{});
        task._chapterLegacySizeBytes = record?.sizeBytes ?? 0;
        task.chapterRoot = record?.root ??
            task.chapterRoot ??
            await _resolveOnlineDownloadRoot();
        task.chapterDirectory = record?.directory ??
            task.chapterDirectory ??
            _safeName(task.taskTitle);
        task.chapterRecordId =
            record?.id ?? task.chapterRecordId ?? task.taskId;
        task.completedChapters.clear();
        if (!isLegacyResume) {
          task._chapterVerified.addAll(task._chapterPreserved
              .where((index) => task.chapterPageCounts.containsKey(index)));
        }
        final requested = task.requestedChapters.toSet();
        task._chapterVerificationPending.addAll(task._chapterPreserved.where(
            (index) =>
                requested.contains(index) &&
                !task._chapterVerified.contains(index)));
        task.completedChapters.addAll(task._chapterVerified);
        // currentEp changes priority only; it is never completion evidence.
        if (isLegacyResume && requested.contains(task.currentEp - 1)) {
          task._chapterResumeIndex = task.currentEp - 1;
        }
        task._chapterResumeInitialized = true;
      }
      final root = Directory(p.join(task.chapterRoot!, task.chapterDirectory!));
      if (!p.isWithin(p.normalize(task.chapterRoot!), p.normalize(root.path))) {
        throw const FormatException('章节下载目录超出下载根');
      }
      _ensurePixivMergeWritableRoot(task.chapterRoot!, '章节下载写入');
      await root.create(recursive: true);
      checkRun();
      // Persist initialization/legacy migration state before any new work.
      await _saveQueue(requireSuccess: true);
      if (task.taskCover.isNotEmpty) {
        try {
          await _writeChapterPage(
              task, 0, task.taskCover, p.join(root.path, 'cover'),
              cover: true);
          final cover = File(
              p.join(root.path, 'cover${_imageExtension(task.taskCover)}'));
          if (await cover.exists()) {
            task._chapterCoverBytes = await cover.length();
            await LocalLibraryManager().registerDownloadedCover(
                _chapterItem(task, root),
                rootPath: task.chapterRoot!,
                directory: task.chapterDirectory!);
          }
        } catch (error) {
          checkRun();
          // Missing covers do not discard successfully downloaded chapters.
          LogManager.addLog(LogLevel.warning, 'OnlineDownload',
              'Chapter cover failed: $error');
        }
      }
      // JM isolates chapter failures so one refused page cannot stop the rest
      // of the requested chapters. Other sources keep the original fail-fast
      // behavior. Attempted chapters prevent an infinite retry of the same
      // failure inside one run.
      final attemptedChapters = <int>{};
      final chapterFailures = <({int chapter, Object error})>[];
      while (true) {
        // Added indexes are only runnable after their durable enqueue succeeds.
        // Enqueue itself never waits for the runner, so this does not deadlock.
        await _chapterEnqueueTail;
        checkRun();
        final pending = task.requestedChapters
            .where((index) =>
                !task.completedChapters.contains(index) &&
                !attemptedChapters.contains(index))
            .toList();
        if (pending.isEmpty) break;
        final cursor = task._chapterResumeIndex;
        final index =
            cursor != null && pending.contains(cursor) ? cursor : pending.first;
        try {
          task._chapterResumeIndex = index;
          task.currentEp = index + 1;
          task.currentEpName = _chapterNames(task)[index];
          task.currentPage = 0;
          task.totalPages = 0;
          _notify();
          // Persist the precise next/problem chapter before requesting its pages.
          await _saveQueue(requireSuccess: true);
          checkRun();
          if (task._chapterVerificationPending.contains(index) &&
              task.chapterPageCounts[index] != null) {
            final inspected = await _inspectChapterFiles(
                root.path, index, task.chapterPageCounts[index]);
            checkRun();
            if (inspected.complete) {
              await _commitChapter(task, root, index, inspected.bytes);
              _notify();
              continue;
            }
            task._chapterPreserved.remove(index);
          }
          final content = await _loadChapter(task, index);
          checkRun();
          if (content.error) throw Exception(content.errorMessageWithoutNull);
          final urls = content.data;
          if (urls.isEmpty) throw Exception('第${index + 1}章没有图片');
          task.totalPages = urls.length;
          task.chapterPageCounts[index] = urls.length;
          final epDir = Directory(p.join(root.path, '${index + 1}'));
          await epDir.create(recursive: true);
          final errors = <({int page, Object error})>[];
          final configuredPages =
              (int.tryParse(appdata.settings[79]) ?? 6).clamp(1, 16);
          // Only JM pages hold a recombination slot while they download. Its
          // shared scheduler has 8 total slots (running + queued), so clamping
          // here is the backpressure that keeps a 9+ page chapter alive.
          //
          // JS 源另有一条上限：取每张图都要先在 **UI isolate** 上跑源的
          // `comic.onImageLoad`（拿防盗链 headers），且 `loadImageBytes` 把整张
          // 图字节一次性读进内存（宿主 `fetchBytes` 上限 20MB/张）。按设置里的
          // 16 路并发会同时跑 16 次 JS 求值 + 最多 320MB 字节驻留，低端机上
          // 详情页/阅读器都会卡；3 路与阅读器预取量级一致，瓶颈本就在宿主网络。
          final pageConcurrency = source == 'jm'
              ? math.min(configuredPages, _jmMaximumConcurrentDownloadPages)
              : task.isJsSource
                  ? math.min(configuredPages, _jsMaximumConcurrentDownloadPages)
                  : configuredPages;
          final semaphore = _Semaphore(pageConcurrency);
          await Future.wait(List.generate(
              urls.length,
              (page) => semaphore.run(() async {
                    checkRun();
                    try {
                      await _writeChapterPage(task, index, urls[page],
                          p.join(epDir.path, '${page + 1}'));
                      task.currentPage++;
                      _notify();
                    } catch (error) {
                      errors.add((page: page, error: error));
                    }
                  })));
          checkRun();
          // JM keeps a sequential retry for transport failures only. A
          // deterministic recombine refusal is never replayed in the same run.
          if (source == 'jm' &&
              !await _chapterFilesComplete(root.path, index, urls.length)) {
            final retryablePages = errors
                .where((entry) => entry.error is! JmRecombineLimit)
                .map((entry) => entry.page)
                .toSet();
            for (final page in retryablePages) {
              final base = p.join(epDir.path, '${page + 1}');
              final exists = await _chapterNumberExists(epDir, page + 1);
              if (exists) continue;
              try {
                await _writeChapterPage(task, index, urls[page], base);
              } catch (error) {
                checkRun();
                if (error is _OnlineDownloadCancelled ||
                    error is ImageWorkCancelled) {
                  rethrow;
                }
                errors.add((page: page, error: error));
              }
            }
          }
          final inspected =
              await _inspectChapterFiles(root.path, index, urls.length);
          checkRun();
          if (!inspected.complete) {
            if (errors.isEmpty) {
              throw Exception('第${index + 1}章未完整下载');
            }
            // Prefer the terminal refusal so its width/height/estimate fields
            // survive into task.error instead of a transient transport error.
            final failure = errors.firstWhere(
                (entry) => entry.error is JmRecombineLimit,
                orElse: () => errors.first);
            throw Exception(
                '第${index + 1}章 第${failure.page + 1}页：${failure.error}');
          }
          task.currentPage = urls.length;
          await _commitChapter(task, root, index, inspected.bytes);
          _notify();
        } catch (error) {
          // Cancellation must pass through untouched: it is not a chapter
          // failure and the run generation/pause logic still owns it.
          if (error is _OnlineDownloadCancelled ||
              error is ImageWorkCancelled) {
            rethrow;
          }
          if (source != 'jm') rethrow;
          attemptedChapters.add(index);
          chapterFailures.add((chapter: index, error: error));
          LogManager.addLog(LogLevel.error, 'OnlineDownload',
              'task=${task.id} chapter=${index + 1} failed, continuing: $error');
        }
      }
      if (chapterFailures.isNotEmpty) {
        throw _ChapterFailures(chapterFailures
            .map((failure) =>
                _describeChapterFailure(failure.chapter, failure.error))
            .join('；'));
      }
      task.completed = true;
      LogManager.addLog(
          LogLevel.info,
          'OnlineDownloadCompletion',
          'task=${task.id} phase=completed chapters='
              '${task.completedChapters.length}/${task.requestedChapters.length}');
    } on _OnlineDownloadCancelled {
      // 章节任务多一道代际判定：runGeneration 变了说明这一趟已被新一轮
      // 重启替代，本趟的收尾不应再写状态（保留原有语义）。
      if (runGeneration == task.chapterCancellationGeneration) {
        _settleTaskInterruption(task, runPauseEpoch);
      }
    } catch (error, stackTrace) {
      if (runGeneration == task.chapterCancellationGeneration &&
          !task.paused &&
          !task.cancelled &&
          !task.waitingForNetwork) {
        task.error = error.toString();
      }
      LogManager.addLog(
          LogLevel.error, 'OnlineDownload', '$error\n$stackTrace');
    } finally {
      // JM 重组调度器的「下载活跃」标记必须与**真正进入下载执行**的窗口重合，
      // 不能按任务队列状态打（排队/暂停/网络等待期间的 JM 任务并不抢重组槽）。
      // 幂等：一般已由 `_runTask` 的 finally 置回，这里兜住「异常跳过 _runTask」的路径。
      if (task.sourceKey == 'jm') JmRecombine.setDownloadActive(false);
      _finishActiveTask(task);
      task.stopSpeedTimer();
      unawaited(_saveQueue());
      _notify();
      _scheduleNext();
    }
  }

  Future<bool> _chapterNumberExists(Directory directory, int page) async {
    for (final ext in [
      '.png',
      '.webp',
      '.jpg',
      '.jpeg',
      '.gif',
      '.avif',
      '.bmp'
    ]) {
      final file = File(p.join(directory.path, '$page$ext'));
      if (await file.exists() && await file.length() > 0) return true;
    }
    return false;
  }

  /// ehentai 专用下载执行体（单画廊多图、无章节、根目录平铺）。
  ///
  /// 逐页 [EhNetwork.getEhImageUrl]（`preflightVerify: false`，不发试探性 GET）解密拿
  /// 直链，再带图片鉴权三件套 header 写盘到根目录 `1.{ext}…pageCount.{ext}`；直链是否
  /// 命中 509 由下载响应头判定，命中则 [EhNetwork.retryEhImageUrlWithNL] 换 CDN 节点
  /// 重试。完成后写 [DownloadedGallery]（真实页数）落库。
  Future<void> _runEhentaiTask(OnlineDownloadTask task) async {
    if (_running) return;
    _running = true;
    task.startSpeedTimer(_notify);
    _notify();
    final gallery = task._gallery!;
    // 003：本次运行的暂停凭据快照（见 _shouldCancelAfterInterrupt）。
    final runPauseEpoch = task.pauseEpoch;
    try {
      final downloadRoot = await _resolveOnlineDownloadRoot();
      final safeDirectory = _safeName(gallery.title);
      final root =
          Directory('$downloadRoot${Platform.pathSeparator}$safeDirectory');
      await root.create(recursive: true);

      if (task.downloadType == 0) {
        // ── 逐页模式 ────────────────────────────────────────────────────────
        final headers = EhNetwork().galleryHeaders(gallery.link);

        if (gallery.coverPath.isNotEmpty) {
          final coverUrl =
              gallery.coverPath.replaceFirst('s.exhentai.org', 'ehgt.org');
          try {
            await _downloadCover(
              task,
              coverUrl,
              File('${root.path}${Platform.pathSeparator}cover.jpg'),
              headers: headers,
            );
          } catch (e) {
            LogManager.addLog(
                LogLevel.warning, 'OnlineDownload', 'eh cover failed: $e');
          }
        }

        final totalPages = int.tryParse(gallery.maxPage) ?? 0;
        if (totalPages <= 0) {
          throw Exception('Invalid gallery page count: ${gallery.maxPage}');
        }
        task.currentEp = 1;
        task.currentEpName = gallery.title;
        // 续传：不无条件重置 currentPage（暂停/失败前的进度需要保留）；
        // totalPages 每次都以画廊真实页数重新赋值，不受续传影响。
        task.totalPages = totalPages;
        _notify();

        // 页级流水线（reader页解析+解密+下载）并发度，与 picacg/jm/nhentai 统一读
        // settings[79]。ehgt.org 的 3 并发官方限流契约不受影响：真实字节下载
        // （_downloadFileOnce）过 acquireEhgtSlot，共用 EhNetwork 单例的同一个
        // ehgtLoading 计数器，指向 ehgt.org/s.exhentai.org 的在途请求总数仍被硬卡在 3。
        // 下载链路已取消试探性 GET，故一张图只占一个 ehgt 配额槽（过去是两个）。
        final ehConcurrency = int.tryParse(appdata.settings[79]) ?? 6;
        final semaphore = _Semaphore(ehConcurrency);
        var completedPages = 0;
        final errors = <String>[];
        final futures = <Future<void>>[];
        for (var pageIndex = 0; pageIndex < totalPages; pageIndex++) {
          _throwIfCancelled(task);
          final page = pageIndex + 1;
          // 续传兜底：本地文件已存在（暂停/失败前已下载完成）直接计入完成数，
          // 不再对该页发起 getEhImageUrl 网络请求——避免"缓慢爬升"式空转
          // （旧实现必须先跑完整解密请求才能判断是否需要下载，这才是真正耗时点）。
          if (_ehPageFileExists(root, page)) {
            completedPages++;
            task.currentPage = completedPages;
            _notify();
            continue;
          }
          futures.add(semaphore.run(() async {
            _throwIfCancelled(task);
            try {
              // preflightVerify: false —— 不再发试探性 GET，直链可用性由下面这次
              // 真实下载的响应头判定，每张图只发一次图片请求。
              var (imageUrl, nl) = await EhNetwork()
                  .getEhImageUrl(gallery, page, preflightVerify: false);
              // 509/失效节点重试：命中 text/html、非 2xx 或空直链就用 nl 换 CDN
              // 节点重取直链，最多 4 次下载尝试（与移除的 _verifyImageReachable
              // 内部 retryTimes==4 上限对齐），4 次仍失败才记该页失败。
              var attempts = 0;
              while (true) {
                final file = File(
                  '${root.path}${Platform.pathSeparator}$page${_imageExtension(imageUrl)}',
                );
                try {
                  // preflightVerify:false 时网络层不再校验直链，reader 页结构变化/
                  // 被风控页替换会解析出空串（showpage 回退分支）或字面量 "null"
                  // （MPV 分支 apiJson['i'] 为 null）。这类直链发出去只会拿到无意义
                  // 的错误，等同「节点不可用」，走同一条 nl 换节点路径——旧预检链路
                  // 由 _verifyImageReachable 的 `if (image.isEmpty) throw` 挡住并重试。
                  if (!imageUrl.startsWith('http')) {
                    throw _EhImageLimitReachedException(imageUrl, 'empty url');
                  }
                  await _downloadFile(task, imageUrl, file,
                      headers: headers, detectEhLimitPage: true);
                  break;
                } on _EhImageLimitReachedException {
                  attempts++;
                  if (attempts >= 4) {
                    throw Exception(
                        'Failed to load image.\nMaximum number of retries reached.');
                  }
                  (imageUrl, nl) = await EhNetwork()
                      .retryEhImageUrlWithNL(gallery, page, nl);
                }
              }
            } catch (e) {
              if (e is _OnlineDownloadCancelled) rethrow;
              errors.add('page $page: $e');
              LogManager.addLog(LogLevel.warning, 'OnlineDownload',
                  'eh page $page failed: $e');
              return;
            }
            // 已完成页数量计数（而非页序直接赋值），保证并发乱序完成时进度单调递增。
            completedPages++;
            task.currentPage = completedPages;
            _notify();
          }));
          if (pageIndex % 5 == 0) {
            unawaited(_saveQueue());
          }
        }
        await Future.wait(futures);
        _throwIfCancelled(task);
        if (completedPages == 0) {
          throw Exception(
              errors.isNotEmpty ? errors.first : 'No page downloaded');
        }

        final item = DownloadedGallery(
          galleryTitle: gallery.title,
          subtitle: gallery.subTitle ?? '',
          uploader: gallery.uploader,
          link: gallery.link,
          coverPath: gallery.coverPath,
          size: _directoryMb(root),
          tagList: gallery.toBrief().tags,
          sourceTime: gallery.time,
          pageCount: completedPages,
        )
          ..directory = safeDirectory
          ..time = DateTime.now();
        await _upsertDownloadRecord(
          rootPath: downloadRoot,
          item: item,
          directory: safeDirectory,
        );
        task.completed = true;
        ImageBackgroundNotifications.committed(
            p.join(downloadRoot, safeDirectory));
        App.notifyLocalDataChanged(
          refreshApp: false,
          coverIdentity: task.coverIdentity,
        );
      } else if (task.downloadType == 1 || task.downloadType == 2) {
        // ── 归档模式（type 1=Original / 2=Resample）───────────────────────
        final archiveUrl = gallery.auth?['archiveDownload'];
        if (archiveUrl == null || archiveUrl.isEmpty) {
          throw Exception('归档下载 URL 缺失（画廊 auth["archiveDownload"] 为 null）');
        }

        task.currentEp = 1;
        task.currentEpName = gallery.title;
        task.currentPage = 0;
        task.totalPages = 100; // 用百分比模拟；实际字节进度下方更新
        _notify();

        // 1. 取 zip 真实链接（会实际扣积分，务必在用户确认后才走到此处）
        final linkRes = await EhNetwork()
            .getArchiveDownloadLink(archiveUrl, task.downloadType);
        if (linkRes.error) {
          throw Exception('获取归档链接失败：${linkRes.errorMessageWithoutNull}');
        }
        final zipUrl = linkRes.data;

        // 2. 流式下载 zip 到 temp.zip，用字节进度模拟页进度
        final tempZip = File('${root.path}${Platform.pathSeparator}temp.zip');
        final dio = logDio();
        final cancelToken = CancelToken();
        task.addToken(cancelToken);
        try {
          int received = 0;
          int? total;
          await dio.download(
            zipUrl,
            tempZip.path,
            cancelToken: cancelToken,
            options: Options(headers: EhNetwork().galleryHeaders(gallery.link)),
            onReceiveProgress: (rcv, ttl) {
              received = rcv;
              total = ttl > 0 ? ttl : null;
              task.onData(rcv - received);
              if (total != null) {
                task.currentPage = ((received / total!) * 90).round();
                _notify();
              }
            },
          );
        } finally {
          task.removeToken(cancelToken);
        }
        _throwIfCancelled(task);

        // 3. 解压 zip
        task.currentPage = 91;
        _notify();
        final bytes = await tempZip.readAsBytes();
        final archive = ZipDecoder().decodeBytes(bytes);
        final imageFiles = archive.files
            .where((f) =>
                f.isFile &&
                f.name != 'cover.jpg' &&
                RegExp(r'\.(jpe?g|png|webp|gif)$', caseSensitive: false)
                    .hasMatch(f.name))
            .toList()
          ..sort((a, b) => a.name.compareTo(b.name));

        // 封面（若归档包含 cover.jpg 则保留，否则单独不处理）
        final coverEntry = archive.files.firstWhere(
          (f) => f.isFile && f.name == 'cover.jpg',
          orElse: () => ArchiveFile.noCompress('__none__', 0, Uint8List(0)),
        );
        if (coverEntry.name != '__none__') {
          await File('${root.path}${Platform.pathSeparator}cover.jpg')
              .writeAsBytes(coverEntry.content as List<int>);
        }

        // 4. 按序重命名写盘：0.ext / 1.ext ...
        for (var i = 0; i < imageFiles.length; i++) {
          _throwIfCancelled(task);
          final entry = imageFiles[i];
          final ext = entry.name.contains('.')
              ? '.${entry.name.split('.').last.toLowerCase()}'
              : '.jpg';
          final dest =
              File('${root.path}${Platform.pathSeparator}${i + 1}$ext');
          await dest.writeAsBytes(entry.content as List<int>);
          task.currentPage = 91 + ((i / imageFiles.length) * 8).round();
          _notify();
        }
        task.currentPage = 99;
        _notify();

        // 5. 删 temp.zip
        if (await tempZip.exists()) await tempZip.delete();

        if (imageFiles.isEmpty) {
          throw Exception('归档解压后无图片文件');
        }

        final item = DownloadedGallery(
          galleryTitle: gallery.title,
          subtitle: gallery.subTitle ?? '',
          uploader: gallery.uploader,
          link: gallery.link,
          coverPath: gallery.coverPath,
          size: _directoryMb(root),
          tagList: gallery.toBrief().tags,
          sourceTime: gallery.time,
          pageCount: imageFiles.length,
        )
          ..directory = safeDirectory
          ..time = DateTime.now();
        await _upsertDownloadRecord(
          rootPath: downloadRoot,
          item: item,
          directory: safeDirectory,
        );
        task.currentPage = 100;
        task.completed = true;
        ImageBackgroundNotifications.committed(
            p.join(downloadRoot, safeDirectory));
        App.notifyLocalDataChanged(
          refreshApp: false,
          coverIdentity: task.coverIdentity,
        );
      } else if (task.downloadType == 3) {
        // ── 磁力模式（应用内 BT → 解开 → 平铺入库）────────────────────────
        await _runEhentaiMagnet(
            task, gallery, downloadRoot, safeDirectory, root);
      } else {
        throw Exception('未知的下载类型：${task.downloadType}');
      }
    } on _OnlineDownloadCancelled {
      _settleTaskInterruption(task, runPauseEpoch);
    } catch (error, stackTrace) {
      if (!task.paused && !task.cancelled && !task.waitingForNetwork) {
        task.error = error.toString();
      }
      LogManager.addLog(
          LogLevel.error, 'OnlineDownload', '$error\n$stackTrace');
    } finally {
      _finishActiveTask(task);
      task.stopSpeedTimer();
      unawaited(_saveQueue());
      _notify();
      _scheduleNext();
    }
  }

  /// 磁力下载执行体：引擎下载 → 停止做种 → 解开 → 平铺 `1.ext..N.ext` → 入库。
  ///
  /// 进度口径（79 §4.5）：字节段 0-90、解开 91-99、完成 100；测速沿用
  /// `_runEhentaiTask` 开头已启动的 `startSpeedTimer`，本方法只把**相邻快照的
  /// `receivedBytes` 差量**交给 `task.onData`（禁止同帧赋值再求差，那是归档分支
  /// 速度恒 0 的成因）。
  ///
  /// 临时目录 `<下载根>/.magnet_temp/<taskId>/` 的删除点只有三处：完成入库成功、
  /// `MagnetImportCancelled`、取消（`cancel`/`removeAll` 的钩子）。暂停 / 等网络 /
  /// 失败都保留，供续传与重试。
  Future<void> _runEhentaiMagnet(
    OnlineDownloadTask task,
    Gallery gallery,
    String downloadRoot,
    String safeDirectory,
    Directory root,
  ) async {
    // 队列守卫（`loadQueue`）只给缺字段的旧任务置 error，并不阻止 `resumeOne`；
    // 这里必须自己判空，不能靠 `!` 强解包把 null-check 文本当成错误文案抛给用户。
    // 文案与队列守卫逐字一致，UI 上看到的是同一句话。
    final torrentInfoHash = task.torrentInfoHash;
    final magnetUri = task.magnetUri;
    if (torrentInfoHash == null ||
        torrentInfoHash.trim().isEmpty ||
        magnetUri == null ||
        magnetUri.trim().isEmpty) {
      throw StateError(_magnetMissingSeedMessage);
    }

    final tempDir =
        Directory(p.join(downloadRoot, '.magnet_temp', task.taskId));
    await tempDir.create(recursive: true);
    final nomedia = File(p.join(downloadRoot, '.magnet_temp', '.nomedia'));
    if (!await nomedia.exists()) {
      await nomedia.writeAsBytes(const <int>[], flush: true);
    }

    // 清掉上一次运行残留的速度桶：`_runEhentaiTask` 在 dispatch 时就启动了
    // 计时器，暂停前的未消费字节会带进本轮（暂停唤醒时先读到旧值）。
    task.resetSpeedWindow();

    task
      ..currentEp = 1
      ..currentEpName = gallery.title
      ..totalPages = 100;
    _notify();

    // `.torrent` 优先（79 §4.4）：能拿到就交给引擎用自带 tracker；拿不到只带
    // magnetUri 继续。失败只记日志，不阻断下载。
    final gid = EhTorrentNetwork.parseGalleryIdentity(gallery.link)?.gid ?? '';
    final hash = torrentInfoHash.trim();
    Uint8List? torrentBytes;
    if (gid.isNotEmpty) {
      final res = await EhTorrentNetwork().downloadTorrentFile(gid, hash);
      if (res.error) {
        LogManager.addLog(
          LogLevel.warning,
          'OnlineDownload',
          'eh magnet torrent file failed: ${res.errorMessageWithoutNull}',
        );
      } else {
        torrentBytes = res.data;
      }
    }

    final engine = _engine;
    final spec = MagnetTaskSpec(
      taskId: task.taskId,
      downloadDirectory: tempDir.path,
      magnetUri: magnetUri,
      torrentBytes: torrentBytes,
      expectedInfoHash: hash,
      stopSeedingAfterComplete: true,
    );

    MagnetEngineState? terminal;
    String? failure;
    // 首帧只用来建立基线，差量从第二帧开始算：`lastReceived` 初值 0 时，首帧
    // 的 receivedBytes 会被当成「这一秒下了这么多」，首秒速度虚高（重新开始/
    // 续传的任务尤其明显，可达数百 MB/s 的假峰值）。
    int? lastReceived;

    // 恢复链固定「先 resume 再 start」：resume 对未知/终态任务是 no-op，start
    // 幂等负责「暂停恢复 / 终态同目录重检 / 未知新建」（79 §4.4）。
    await engine.resume(task.taskId);
    final stream = await engine.start(spec);
    task.onStopRequested = ({required bool cancelled}) {
      unawaited(cancelled
          ? engine.cancel(task.taskId)
          : engine.pause(task.taskId));
    };
    // 运行期的引擎 attach：取消清理（[_cancelMagnetTask]）据此判断「这趟跑着
    // 的引擎会不会自己停」，避免与 `engine.cancel` 抢删除临时目录。
    task.magnetEngineAttached = engine;
    try {
      try {
        await for (final snap in stream) {
          if (task.cancelled || task.paused || task.waitingForNetwork) {
            throw const _OnlineDownloadCancelled();
          }
          if (snap.state == MagnetEngineState.completed) {
            terminal = MagnetEngineState.completed;
            break;
          }
          if (snap.state == MagnetEngineState.error) {
            terminal = MagnetEngineState.error;
            failure = snap.errorMessage;
            break;
          }
          if (snap.state == MagnetEngineState.cancelled) {
            throw const _OnlineDownloadCancelled();
          }
          // 本拍与上一拍快照的差量：既有的每秒计时器据此折算 currentSpeed。
          final previous = lastReceived;
          lastReceived = snap.receivedBytes;
          if (previous != null && snap.receivedBytes > previous) {
            task.onData(snap.receivedBytes - previous);
          }
          task.magnetReceivedBytes = snap.receivedBytes;
          task.magnetTotalBytes = snap.totalBytes;
          if (snap.totalBytes > 0) {
            task.currentPage = ((snap.receivedBytes / snap.totalBytes) * 90)
                .round()
                .clamp(0, 90)
                .toInt();
          }
          task.totalPages = 100;
          _notify();
        }
      } finally {
        task.onStopRequested = null;
        // 引擎侧资源随本趟运行结束一并释放，attach 立刻关掉：取消清理
        // （[_cancelMagnetTask]）只在 attach 非 null 时自己调 engine.cancel，
        // 关掉它就不会在 `engine.cancel` 进行中并发删目录。
        task.magnetEngineAttached = null;
      }
    } on _OnlineDownloadCancelled {
      // 取消（而非暂停/等网络）要清临时目录；暂停保留供续传。
      if (task.cancelled) {
        await _discardMagnetTemp(task);
      }
      rethrow;
    }

    // 流提前关闭（如 Windows cancel 关流）时，先按标志判中断，再判「异常结束」。
    if (task.cancelled || task.paused || task.waitingForNetwork) {
      if (task.cancelled) {
        await _discardMagnetTemp(task);
      }
      throw const _OnlineDownloadCancelled();
    }

    if (terminal == MagnetEngineState.completed ||
        terminal == MagnetEngineState.error) {
      // 释放会话并停止做种；引擎契约 cancel 不删盘，删盘归本层。
      await engine.cancel(task.taskId);
    }
    if (failure != null) {
      LogManager.addLog(
          LogLevel.warning, 'OnlineDownload', 'eh magnet engine error: $failure');
      throw Exception(failure);
    }
    if (terminal != MagnetEngineState.completed) {
      throw Exception('磁力引擎提前结束');
    }

    MagnetImportResult imported;
    try {
      imported = await importMagnetDownload(
        sourceDir: tempDir,
        targetDir: root,
        onProgress: (done, total) {
          task.currentPage = (91 + (done / total * 8).round())
              .clamp(91, 99)
              .toInt();
          _notify();
        },
        isCancelled: () =>
            task.cancelled || task.paused || task.waitingForNetwork,
      );
    } on MagnetImportCancelled {
      await _discardMagnetTemp(task);
      throw const _OnlineDownloadCancelled();
    } on MagnetImportEmptyException {
      await _discardMagnetTemp(task);
      throw Exception('磁力内容中未找到图片');
    }

    if (imported.coverFileName == null && gallery.coverPath.isNotEmpty) {
      try {
        await _downloadCover(
          task,
          gallery.coverPath.replaceFirst('s.exhentai.org', 'ehgt.org'),
          File(p.join(root.path, 'cover.jpg')),
          headers: EhNetwork().galleryHeaders(gallery.link),
        );
      } catch (e) {
        LogManager.addLog(
            LogLevel.warning, 'OnlineDownload', 'eh magnet cover failed: $e');
      }
    }

    await _discardMagnetTemp(task);
    final item = DownloadedGallery(
      galleryTitle: gallery.title,
      subtitle: gallery.subTitle ?? '',
      uploader: gallery.uploader,
      link: gallery.link,
      coverPath: gallery.coverPath,
      size: _directoryMb(root),
      tagList: gallery.toBrief().tags,
      sourceTime: gallery.time,
      pageCount: imported.pageCount,
    )
      ..directory = safeDirectory
      ..time = DateTime.now();
    await _upsertDownloadRecord(
      rootPath: downloadRoot,
      item: item,
      directory: safeDirectory,
    );
    task.currentPage = 100;
    task.completed = true;
    ImageBackgroundNotifications.committed(
        p.join(downloadRoot, safeDirectory));
    App.notifyLocalDataChanged(
      refreshApp: false,
      coverIdentity: task.coverIdentity,
    );
    LogManager.addLog(
      LogLevel.info,
      'OnlineDownload',
      'eh magnet imported: pages=${imported.pageCount} '
          'cover=${imported.coverFileName ?? 'none'}',
    );
  }

  /// 删除某磁力任务的临时目录（幂等）。
  ///
  /// 引擎 `cancel` 只释放会话、不删盘（79 §4.4）；Windows aria2 关闭句柄需要
  /// 一点时间（82 §P1），故这里做少量重试。删除失败只记日志，不盖住业务错误。
  ///
  /// **只负责删盘**：需要「先让引擎释放句柄再删」的入口一律走 [_cancelMagnetTask]。
  Future<void> _discardMagnetTemp(OnlineDownloadTask task) async {
    try {
      final downloadRoot = await _resolveOnlineDownloadRoot();
      final dir =
          Directory(p.join(downloadRoot, '.magnet_temp', task.taskId));
      for (var attempt = 0; attempt < 5; attempt++) {
        if (!await dir.exists()) {
          return;
        }
        try {
          await dir.delete(recursive: true);
          LogManager.addLog(LogLevel.info, 'OnlineDownload',
              'eh magnet temp removed: ${task.taskId}');
          return;
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
      LogManager.addLog(LogLevel.warning, 'OnlineDownload',
          'eh magnet temp remove failed: ${task.taskId}');
    } catch (e) {
      LogManager.addLog(LogLevel.warning, 'OnlineDownload',
          'eh magnet temp cleanup error: ${task.taskId} $e');
    }
  }

  /// 取消磁力任务的**统一清理入口**：先确保引擎收到 cancel，再删临时目录。
  ///
  /// 为什么必须是一个方法（79 §7.9）：`cancel()` / `removeAll()` 在任务的
  /// `onStopRequested` 已被 `_runEhentaiMagnet` 的 `finally` 置空之后调用时，
  /// 旧写法直接删目录，而引擎那头可能仍在写同一个目录 —— Windows aria2 释放
  /// 文件句柄需要时间（`WindowsMagnetEngine.cancel` 内部 remove 后等 100ms），
  /// 删盘与其竞争就会留下删不掉的 `.magnet_temp/<taskId>`。所以这里统一
  /// 「先 `engine.cancel`（等它真的释放句柄）→ 再删目录」。
  ///
  /// 与执行体的分工：`_runEhentaiMagnet` 自己的取消分支在 await-for 内调用
  /// `onStopRequested(cancelled:true)` 让引擎停止；本方法只在任务仍在运行
  /// （[OnlineDownloadTask.magnetEngineAttached] 非 null）时再补一次
  /// `engine.cancel` 并 **await** 它，然后删目录；运行已收尾时 attach 已清空，
  /// 此处只删盘，不会对同一引擎会话并发 cancel/remove。
  Future<void> _cancelMagnetTask(OnlineDownloadTask task) async {
    // 在**第一次 await 之前**同步取 attach：`cancel()` 若发生在某趟运行收尾的
    // 同一拍之后，attach 可能在本方法的后续微任务里才被清空，异步读到 null 就会
    // 漏掉这次 `engine.cancel`（G4 缺陷的另一种再现形式）。
    final engine = task.magnetEngineAttached;
    if (engine != null) {
      try {
        await engine.cancel(task.taskId);
      } catch (e) {
        // 引擎侧可能已释放；删盘仍是尽力而为，日志留证据。
        LogManager.addLog(LogLevel.warning, 'OnlineDownload',
            'eh magnet engine cancel failed: ${task.taskId} $e');
      }
      // 引擎已按本入口释放；执行体若已收尾，它的 finally 读到的是 null 也不会重复调。
      if (identical(task.magnetEngineAttached, engine)) {
        task.magnetEngineAttached = null;
      }
    }
    await _discardMagnetTemp(task);
  }

  /// nhentai 专用下载执行体（单画廊多图、无章节、根目录平铺）。
  ///
  /// 与 ehentai 的差异：nhentai 图片是 CDN 直链，[NhentaiNetwork.getImages] 一次
  /// 性返回全部页 URL（无需逐页解密），故可并发下载。带 Referer 头规避 CDN 防盗链。
  /// 完成后写 [NhentaiDownloadedComic]（id=`nhentai{id}`）落库。
  Future<void> _runNhentaiTask(OnlineDownloadTask task) async {
    if (_running) return;
    _running = true;
    task.startSpeedTimer(_notify);
    _notify();
    final comic = task._nhentaiComic!;
    // 003：本次运行的暂停凭据快照（见 _shouldCancelAfterInterrupt）。
    final runPauseEpoch = task.pauseEpoch;
    try {
      final downloadRoot = await _resolveOnlineDownloadRoot();
      final safeDirectory = _safeName(comic.title);
      final root =
          Directory('$downloadRoot${Platform.pathSeparator}$safeDirectory');
      await root.create(recursive: true);

      const headers = {'Referer': 'https://nhentai.net/'};

      // 封面（失败不阻断正文）。
      if (comic.cover.isNotEmpty) {
        try {
          await _downloadCover(
            task,
            comic.cover,
            File('${root.path}${Platform.pathSeparator}cover.jpg'),
            headers: headers,
          );
        } catch (e) {
          LogManager.addLog(
              LogLevel.warning, 'OnlineDownload', 'nhentai cover failed: $e');
        }
      }

      // 一次性取全部页 CDN 直链。
      final imagesRes = await NhentaiNetwork().getImages(comic.id);
      if (imagesRes.error) {
        throw Exception(imagesRes.errorMessageWithoutNull);
      }
      final urls = imagesRes.data;
      if (urls.isEmpty) {
        throw Exception('No page found');
      }

      task.currentEp = 1;
      task.currentEpName = comic.title;
      task.currentPage = 0;
      task.totalPages = urls.length;
      _notify();

      var completedPages = 0;
      final concurrency = int.tryParse(appdata.settings[79]) ?? 6;
      final semaphore = _Semaphore(concurrency);
      final errors = <String>[];
      final futures = <Future<void>>[];
      for (var pageIndex = 0; pageIndex < urls.length; pageIndex++) {
        _throwIfCancelled(task);
        final url = urls[pageIndex];
        final file = File(
          '${root.path}${Platform.pathSeparator}${pageIndex + 1}${_imageExtension(url)}',
        );
        futures.add(semaphore.run(() async {
          _throwIfCancelled(task);
          try {
            await _downloadFile(task, url, file, headers: headers);
          } catch (e) {
            errors.add('page ${pageIndex + 1}: $e');
            return;
          }
          completedPages++;
          task.currentPage = completedPages;
          _notify();
        }));
      }
      await Future.wait(futures);
      _throwIfCancelled(task);
      if (completedPages == 0) {
        throw Exception(
            errors.isNotEmpty ? errors.first : 'No page downloaded');
      }

      final item = NhentaiDownloadedComic(
        comicID: comic.id,
        title: comic.title,
        size: _directoryMb(root),
        cover: comic.cover,
        tagList: comic.tags['Tags'] ?? const [],
        categorizedTags: comic.tags,
      )
        ..directory = safeDirectory
        ..time = DateTime.now();
      await _upsertDownloadRecord(
        rootPath: downloadRoot,
        item: item,
        directory: safeDirectory,
      );
      task.completed = true;
      ImageBackgroundNotifications.committed(
          p.join(downloadRoot, safeDirectory));
      App.notifyLocalDataChanged(
        refreshApp: false,
        coverIdentity: task.coverIdentity,
      );
    } on _OnlineDownloadCancelled {
      _settleTaskInterruption(task, runPauseEpoch);
    } catch (error, stackTrace) {
      if (!task.paused && !task.cancelled && !task.waitingForNetwork) {
        task.error = error.toString();
      }
      LogManager.addLog(
          LogLevel.error, 'OnlineDownload', '$error\n$stackTrace');
    } finally {
      _finishActiveTask(task);
      task.stopSpeedTimer();
      unawaited(_saveQueue());
      _notify();
      _scheduleNext();
    }
  }

  /// Pixiv 下载执行体（**单本多图、无章节**，与 nhentai 同形态）。
  ///
  /// 数据源是 `/ajax/illust/{id}/pages` 一次返回的完整 URL 列表，故无需逐页
  /// 解密。写盘到根目录 `1.{ext}…N.{ext}`，完成后写 [CustomDownloadedItem]
  /// 落库（Komiic 的历史/收藏类型表已含 `komiic`，Pixiv 走通用的
  /// `CustomDownloadedItem` + `sourceKey='pixiv'`，无需新增模型）。
  ///
  /// 图片使用 **`original`（原图）档**，见 [_pixivPageUrl] 的注释：
  /// 39 号按用户要求把起点从 `regular` 改成 `original` ——
  /// 下载的意义就是拿到原图，下压缩档等于白下。
  Future<void> _runPixivTask(OnlineDownloadTask task) async {
    if (_running) return;
    _running = true;
    task.startSpeedTimer(_notify);
    _notify();
    final comic = task._pixivInfo!;
    // 003：本次运行的暂停凭据快照（见 _shouldCancelAfterInterrupt）。
    final runPauseEpoch = task.pauseEpoch;
    String? lease;
    try {
      final saved = task.pixivTarget;
      if (saved == null) throw StateError('旧下载任务未保存目标，请重新选择下载文件夹');
      final library = PixivLibrary(resolvePixivLibraryRoot(saved['root']!));
      final folder =
          library.folder(saved['folderId']!, libraryId: saved['libraryId']);
      final downloadRoot = folder.path;
      _ensurePixivMergeWritableRoot(downloadRoot, 'Pixiv 下载写入');
      _openDownloadDb(downloadRoot).dispose();
      if (library.find(folder.id, task.taskId) case final existing?) {
        await PixivLibrary.snapshotOf(existing.path);
        task.completed = true;
        ImageBackgroundNotifications.committed(existing.path);
        return;
      }
      final reusable = library
          .copiesOf(task.taskId)
          .where((r) => r.folder.id != folder.id)
          .firstOrNull;
      if (reusable != null) {
        await library.transfer(reusable, folder.id, move: false);
        task.completed = true;
        App.notifyLocalDataChanged(
          refreshApp: false,
          coverIdentity: task.coverIdentity,
        );
        return;
      }
      lease = library.acquireLease(folder.id);
      final safeDirectory = task.pixivBaseName!;
      final root = Directory(
          p.join(downloadRoot, '.pixiv_download_${task.pixivOperationId}'));
      await root.create(recursive: true);
      // Pixiv 图片 CDN 有严格 Referer 防盗链，缺 Referer 会 403。
      const headers = {
        'Referer': 'https://www.pixiv.net/',
        'User-Agent': PixivNetwork.pixivWebUA,
      };

      // 封面（失败不阻断正文）。
      if (comic.coverUrl.isNotEmpty) {
        try {
          await _downloadCover(
            task,
            comic.coverUrl,
            File('${root.path}${Platform.pathSeparator}cover.jpg'),
            headers: headers,
          );
        } catch (e) {
          LogManager.addLog(
              LogLevel.warning, 'OnlineDownload', 'pixiv cover failed: $e');
        }
      }

      final pagesRes = await PixivNetwork().getComicPages(comic.id);
      if (pagesRes.error) {
        throw Exception(pagesRes.errorMessageWithoutNull);
      }
      final pages = pagesRes.data;
      if (pages.isEmpty) {
        throw Exception('No page found');
      }

      task.currentEp = 1;
      task.currentEpName = comic.title;
      task.currentPage = 0;
      task.totalPages = pages.length;
      _notify();

      var completedPages = 0;
      final concurrency = int.tryParse(appdata.settings[79]) ?? 6;
      final semaphore = _Semaphore(concurrency);
      final errors = <String>[];
      final futures = <Future<void>>[];
      for (var pageIndex = 0; pageIndex < pages.length; pageIndex++) {
        _throwIfCancelled(task);
        // 档位回退：regular 为空的老作品退到 small / thumbMini，
        // 避免个别页拿不到 regular 时整页缺失。
        final url = _pixivPageUrl(pages[pageIndex]);
        if (url.isEmpty) {
          errors.add('page ${pageIndex + 1}: empty url');
          continue;
        }
        final file = File(
          '${root.path}${Platform.pathSeparator}${pageIndex + 1}${_imageExtension(url)}',
        );
        futures.add(semaphore.run(() async {
          _throwIfCancelled(task);
          try {
            await _downloadFile(task, url, file, headers: headers);
          } catch (e) {
            errors.add('page ${pageIndex + 1}: $e');
            return;
          }
          completedPages++;
          task.currentPage = completedPages;
          _notify();
        }));
      }
      await Future.wait(futures);
      _throwIfCancelled(task);
      if (completedPages != pages.length) {
        throw Exception(
            errors.isNotEmpty ? errors.first : 'No page downloaded');
      }

      // ── 产物形态（`settings[pixivMultiPageZipSettingIndex]`，默认关）─────────────────────────────
      //
      // 开着时：多图 → 根目录下一个 **store 模式 zip**（仅存储不加密），
      // 单图 → 根目录下一个图片文件。关着时**什么都不做**，产物与改动前逐字节一致。
      //
      // 判定用**作品页数**，不用"下载到的文件数"：某一页下载失败会把多图误判成单图，
      // 那等于把内容截掉。`pageCount` 解析不出来时（0）退回本次页列表长度 ——
      // 那也是"计划的页数"，与某一页下载成功与否无关，不会误判。
      final artifactForm = resolvePixivArtifactForm(
        zipEnabled: true,
        pageCount: pages.length,
      );
      var artifactDirectory = safeDirectory;
      var artifactSizeMb = _directoryMb(root);
      if (artifactForm != PixivArtifactForm.directory) {
        final finalized = await _finalizePixivArtifact(
          form: artifactForm,
          sourceDir: root,
          downloadRoot: downloadRoot,
          baseName: safeDirectory,
        );
        if (finalized == null) throw StateError('产物整理失败，已保留下载暂存，可重试');
        {
          artifactDirectory = finalized.directoryName;
          artifactSizeMb = finalized.sizeMb;
        }
      }

      final item = CustomDownloadedItem(
        id: task.taskId,
        name: comic.title,
        subTitle: comic.author,
        tags: comic.tags,
        sourceKey: 'pixiv',
        sourceName: 'Pixiv',
        cover: comic.coverUrl,
        comicId: comic.id,
        downloadedEps: const <int>[0],
        comicSize: artifactSizeMb,
        // 作品级原图尺寸，直接来自详情响应，**不需要解码任何图片**。
        //
        // 语义说明：`PixivComicInfo.width/height` 是**作品级**（首图）尺寸，
        // 逐页尺寸在 `/ajax/illust/{id}/pages` 的 `PixivPage.width/height`。
        // 列表按真实比例排版只需要一个作品级比例，故存这个；
        // **不要**为了"更准"改成逐页存储 —— 多页作品各页尺寸通常一致，
        // 而逐页存会把 `json` 撑大且消费侧还得决定用哪一页。
        width: comic.width,
        height: comic.height,
        pageCount: pages.length,
        authorId: comic.authorId,
      )
        ..directory = artifactDirectory
        ..time = DateTime.now();
      await _upsertDownloadRecord(
        rootPath: downloadRoot,
        item: item,
        // 落库的 `directory` 就是产物的名字：目录形态是目录名，压缩包/单图形态是
        // **文件名**（含扩展名）。读取侧靠它拼出绝对路径，写错了症状是
        // "下载成功但列表里看不到内容"。
        directory: artifactDirectory,
      );
      final coverIdentity = task.coverIdentity;
      final committedPath = p.join(downloadRoot, artifactDirectory);
      try {
        if (coverIdentity != null) {
          await removeLocalCoverSource(coverIdentity, root.path);
        }
        await _deletePixivSourceDir(root);
      } finally {
        ImageBackgroundNotifications.committed(committedPath);
        App.notifyLocalDataChanged(
          refreshApp: false,
          coverIdentity: coverIdentity,
        );
      }
      task.completed = true;
    } on _OnlineDownloadCancelled {
      _settleTaskInterruption(task, runPauseEpoch);
    } catch (error, stackTrace) {
      if (!task.paused && !task.cancelled && !task.waitingForNetwork) {
        task.error = error.toString();
      }
      LogManager.addLog(
          LogLevel.error, 'OnlineDownload', '$error\n$stackTrace');
    } finally {
      if (lease != null) PixivLibrary.releaseLease(lease);
      _finishActiveTask(task);
      task.stopSpeedTimer();
      unawaited(_saveQueue());
      _notify();
      _scheduleNext();
    }
  }

  /// 把刚下载好的 Pixiv 图片目录整理成 [form] 指定的产物形态。
  ///
  /// 返回 null = **降级**：产物保持目录形态，调用方按目录名落库。
  ///
  /// ## 两条不能破的规矩
  ///
  /// 1. **顺序**：先确认 zip 写成功（`packagePixivDirectoryToStoreZip` 内部会用
  ///    `ArchiveReadingService.getIndex` 打开校验），**再**删原图片目录。反过来的话，
  ///    写失败就等于把用户刚下载的内容删了 —— 这是本功能唯一会丢数据的地方。
  /// 2. **降级而非失败**：打包异常（磁盘写满、无权限、包写坏…）一律吞掉并保留目录
  ///    形态，绝不让"整理产物"把一次已经成功的下载变成失败。真实数据都还在原目录里，
  ///    用户最多是没拿到压缩包。
  ///
  /// 关于**磁盘空间**：没有做"打包前预检剩余空间" —— Dart 没有跨平台的空闲空间 API，
  /// 为此加平台通道/新依赖不值得。空间不足会以 `FileSystemException` 的形式在写入时
  /// 抛出，被下面的 catch 接住，效果与"预检发现不够"完全相同：放弃打包、保留目录。
  Future<({String directoryName, double sizeMb})?> _finalizePixivArtifact({
    required PixivArtifactForm form,
    required Directory sourceDir,
    required String downloadRoot,
    required String baseName,
  }) async {
    try {
      switch (form) {
        case PixivArtifactForm.archive:
          final fileName = pixivArtifactFileName(
            form: form,
            baseName: baseName,
          )!;
          final zipFile = File(
            '$downloadRoot${Platform.pathSeparator}$fileName',
          );
          await packagePixivDirectoryToStoreZip(
            sourceDir: sourceDir,
            target: File(p.join(downloadRoot, '.pixiv_pending_$fileName')),
          );
          // 走到这里 = zip 已落地并**校验通过**：**从这一刻起产物就是这个包**，
          // 下面的删目录只是清理。清理失败（权限等）不算打包失败 ——
          // 包是完整的，记录就该指向包；最坏情况只是磁盘上多留一份原目录。
          final staged = File(p.join(downloadRoot, '.pixiv_pending_$fileName'));
          if (await zipFile.exists()) {
            final expected = await PixivLibrary.snapshotOf(staged.path);
            if (!await PixivLibrary.matchesSnapshot(zipFile.path, expected)) {
              throw StateError('目标文件已存在且内容不同');
            }
            await staged.delete();
          } else {
            await staged.rename(zipFile.path);
          }
          return (
            directoryName: fileName,
            sizeMb: await _fileMb(zipFile),
          );
        case PixivArtifactForm.singleImage:
          final pages = await listPixivPageFiles(sourceDir);
          // 只留一个文件的前提是**目录里确实只有一页**。页数来源（作品详情响应）
          // 与实际下载结果万一不一致，多出来的页会被这一步直接丢掉 ——
          // 宁可退回目录形态，也不能悄悄少给用户几页。
          if (pages.length != 1) {
            return null;
          }
          final page = pages.single;
          final fileName = pixivArtifactFileName(
            form: form,
            baseName: baseName,
            imageExtension: pixivExtensionOf(page.path),
          )!;
          final target = File(
            '$downloadRoot${Platform.pathSeparator}$fileName',
          );
          // 用"复制 + 校验 + 删目录"而不是 `rename`：`rename` 在"删掉目标 → 改名"
          // 之间有一段**目标不存在**的窗口（此时旧记录会指向一个不存在的路径），
          // 复制则是新文件先完整落地，任何时刻都至少有一份完整数据。
          final staged = File(p.join(downloadRoot, '.pixiv_pending_$fileName'));
          await page.copy(staged.path);
          if (await staged.length() != await page.length()) {
            throw StateError('single image artifact size mismatch');
          }
          if (await target.exists()) {
            if (!await PixivLibrary.matchesSnapshot(
                target.path, await PixivLibrary.snapshotOf(page.path))) {
              throw StateError('目标文件已存在且内容不同');
            }
            await staged.delete();
          } else {
            await staged.rename(target.path);
          }
          return (
            directoryName: fileName,
            sizeMb: await _fileMb(target),
          );
        case PixivArtifactForm.directory:
          return null;
      }
    } catch (error, stackTrace) {
      // 降级路径：不抛、不删原目录，只留一条日志。
      LogManager.addLog(
        LogLevel.warning,
        'OnlineDownload',
        'pixiv artifact packaging skipped, keeping directory form: '
            '$error\n$stackTrace',
      );
      return null;
    }
  }

  /// 产物已经校验通过之后清理原图片目录。
  ///
  /// **删不掉不算失败**：包/文件已经完整且会被记进数据库，原目录只是多余副本。
  /// 把它降级成"打包失败"反而会让记录指回目录，把一份已验证的好产物白白丢掉。
  Future<void> _deletePixivSourceDir(Directory sourceDir) async {
    try {
      await sourceDir.delete(recursive: true);
    } catch (error, stackTrace) {
      LogManager.addLog(
        LogLevel.warning,
        'OnlineDownload',
        'pixiv source directory cleanup failed (artifact kept): '
            '$error\n$stackTrace',
      );
    }
  }

  Future<double> _fileMb(File file) async {
    try {
      return await file.length() / 1024 / 1024;
    } catch (_) {
      return 0;
    }
  }

  /// Pixiv 单页取 URL：**`original` 优先**，空则退 `regular` → `small` → `thumbMini`。
  ///
  /// ## 为什么必须是 original（39 号修正）
  ///
  /// 此前这里取的是 `regular`（约 1200px 长边），理由是"原图可达数十 MB/页，
  /// 整套作品会成倍放大"。用户明确否掉了这个取舍：
  /// 「pixiv 的下载图不是原图？不然你以为为什么下载，不是直接阅读」——
  /// **下载的意义就是拿到原图**：下 `regular` 的话，用户在阅读器里看到的
  /// 与在线阅读没有区别，下载这件事本身就失去了价值。
  ///
  /// ## 回退链与阅读侧同构，但**起点不同**
  ///
  /// - 下载：`original` → `regular` → `small` → `thumbMini`
  ///   （`parsePixivPages` 已把缺失的 `original` 预处理成 `regular`，
  ///   所以老作品不下发原图时这里拿到的仍是可用的次一档）；
  /// - 在线阅读（`PixivReadingData`）：默认仍从 `regular` 起
  ///   （省流量；本地图的解码质量由「插画/图集高清模式」那个开关控制）。
  ///
  /// ⚠️ **体积是明确接受的代价**：原图单页可达数 MB 到数十 MB。
  String _pixivPageUrl(PixivPage page) {
    for (final candidate in <String>[
      page.original,
      page.regular,
      page.small,
      page.thumbMini,
    ]) {
      if (candidate.trim().isNotEmpty) return candidate;
    }
    return '';
  }

  /// Komiic 下载执行体（**有章节**，与 jm 同形态）。
  ///
  /// 逐章 `getImages(chapterId)` 取该章全部图片 URL，写到每章独立的数字目录
  /// `1/`、`2/`…（与 jm 的目录约定一致，便于 `LocalReadingData` 按 ep 定位）。
  /// 完成后写 [CustomDownloadedItem]，`sourceKey` 用**大写 `'Komiic'`**
  /// 以对齐历史/收藏侧的既有约定。
  Future<void> _runKomiicTask(OnlineDownloadTask task) => _runChapterTask(task);

  /// jm 专用下载：下载字节 → 图块重组 → 写盘
  /// [basePath] 不含扩展名；最终扩展名由重组结果决定（重组→.png，不重组→原始）
  /// [allowRecombine] false 时直接存原始字节，不重组（封面用）
  Future<void> _downloadJmFile(
    OnlineDownloadTask task,
    String url,
    String basePath, {
    required String chapterId,
    required String pictureName,
    required String originalExtension,
    bool allowRecombine = true,
  }) async {
    _throwIfCancelled(task);
    final generation = task.chapterCancellationGeneration;
    final abort = StreamImageAbortSignal();
    task._imageAborts.add(abort);
    void checkInvocation() {
      _throwIfCancelled(task);
      // A quick resume cannot revive a page from the stopped invocation.
      if (abort.isAborted || generation != task.chapterCancellationGeneration) {
        throw const _OnlineDownloadCancelled();
      }
    }

    try {
      // 已存在检查：任一可能的扩展名命中即视为已下载
      for (final ext in const ['.png', '.webp', '.jpg', '.jpeg', '.gif']) {
        final existing = File('$basePath$ext');
        if (await existing.exists() && await existing.length() > 0) {
          checkInvocation();
          return;
        }
      }
      await Directory(basePath).parent.create(recursive: true);

      // 下载原始字节（带重试）
      Uint8List? raw;
      var attempt = 0;
      while (true) {
        checkInvocation();
        attempt++;
        try {
          raw = await _downloadJmBytes(task, url);
          break;
        } catch (error) {
          checkInvocation();
          if (attempt >= 3) rethrow;
          final msg = error.toString();
          final retryable = isRetryableHttpImageError(error) ||
              msg.contains('HandshakeException') ||
              msg.contains('SocketException') ||
              msg.contains('Connection');
          if (!retryable) rethrow;
          await Future<void>.delayed(const Duration(seconds: 2));
        }
      }
      checkInvocation();
      if (raw.isEmpty) throw const HttpImageBodyException('empty-body');

      // 图块重组（若允许）
      if (allowRecombine) {
        // Staging is independent of the encoding and of the final extension.
        final staging = File('$basePath.part');
        try {
          final customRecombiner = _jmFileRecombiner;
          final result = customRecombiner != null
              ? await customRecombiner(
                  raw,
                  epsId: chapterId,
                  scrambleId: kJmScrambleId,
                  pictureName: pictureName,
                  originalExtension: originalExtension,
                  stagingPath: staging.path,
                  encoding: task.jmImageEncoding,
                  abortSignal: abort,
                )
              : await _defaultJmFileRecombiner(
                  raw,
                  epsId: chapterId,
                  scrambleId: kJmScrambleId,
                  pictureName: pictureName,
                  originalExtension: originalExtension,
                  stagingPath: staging.path,
                  encoding: task.jmImageEncoding,
                  abortSignal: abort,
                  // 056：任务入队时的快照，不读当前设置。
                  maximumWorkingBytes: task.jmRecombineMemoryLimit.bytes,
                );
          checkInvocation();
          // Only a successful commit publishes a page. `segments <= 1` pages
          // keep their original extension (e.g. .webp), never .png/.jpg.
          await commitDownloadStreamFile(
            staging: staging,
            target: File('$basePath${result.extension}'),
            expectedLength: result.length,
            checkCancelled: checkInvocation,
          );
        } finally {
          if (await staging.exists()) {
            try {
              await staging.delete();
            } catch (_) {}
          }
        }
      } else {
        // 封面等不重组的：直接存原始
        await writeDownloadStreamFile(
          target: File('$basePath$originalExtension'),
          stream: Stream.value(raw),
          checkCancelled: checkInvocation,
          expectedLength: raw.length,
        );
      }
    } catch (_) {
      checkInvocation();
      rethrow;
    } finally {
      task._imageAborts.remove(abort);
      abort.abort();
    }
  }

  Future<Uint8List> _downloadJmBytes(
      OnlineDownloadTask task, String url) async {
    final dio = _imageDio ?? logDio();
    final cancelToken = CancelToken();
    task.addToken(cancelToken);
    try {
      return await fetchHttpImageBytes(dio, url,
          headers: getJmImgHeaders(),
          maximumBytes: 64 << 20,
          cancelToken: cancelToken,
          checkCancelled: () => _throwIfCancelled(task),
          onChunk: task.onData);
    } finally {
      task.removeToken(cancelToken);
      if (_imageDio == null) dio.close();
    }
  }

  /// 封面先走共享缓存，再以原子流写入下载目录；下载原件不成为可回收实体。
  Future<void> _downloadCover(OnlineDownloadTask task, String url, File file,
      {Map<String, String> headers = const {}}) async {
    final abort = StreamImageAbortSignal();
    final pauseEpoch = task.pauseEpoch;
    void checkCurrent() {
      _throwIfCancelled(task);
      if (abort.isAborted || pauseEpoch != task.pauseEpoch) {
        throw const _OnlineDownloadCancelled();
      }
    }

    checkCurrent();
    final identity = task.coverIdentity;
    if (identity == null) throw StateError('下载封面缺少作品身份');
    if (await file.exists() && await file.length() > 0) {
      checkCurrent();
      await registerLocalCoverSource(identity, file.parent.path, file.path);
      return;
    }
    task._imageAborts.add(abort);
    StreamImageLoadResult? response;
    try {
      final requestHeaders = Map<String, String>.unmodifiable(headers);
      Future<StreamImageLoadResult> load() {
        if (task.isDeclarative) {
          final runtime = DeclarativeSources.runtimes[task.sourceKey];
          if (runtime == null ||
              !DeclarativeSources.isTaskCurrent(task.sourceKey,
                  task._installationId!, task._definitionRevision!)) {
            throw StateError('源身份或修订已变更');
          }
          final scope = runtime.scope;
          return CoverCache.instance.loadValidatedSource(identity, url,
              scope: scope,
              requestCategory: CoverOwnerKind.downloadQueue,
              abortSignal: abort,
              isCurrent: () =>
                  runtime.scope == scope &&
                  DeclarativeSources.isTaskCurrent(task.sourceKey,
                      task._installationId!, task._definitionRevision!),
              load: () => runtime.loadImage(url, expectedScope: scope));
        }
        final hasCredentials = requestHeaders.keys.any((key) => const {
              'cookie',
              'authorization',
              'proxy-authorization'
            }.contains(key.toLowerCase()));
        return CoverCache.instance.loadNetwork(identity, url,
            headers: requestHeaders,
            followRedirects: !hasCredentials,
            requestCategory: CoverOwnerKind.downloadQueue,
            abortSignal: abort,
            manager: _coverImages);
      }

      response = await load();
      checkCurrent();
      var received = 0;
      const maximumBytes = CoverCache.maximumNetworkBytes;
      if ((response.expectedTotalBytes ?? 0) > maximumBytes) {
        throw StateError('封面超过下载字节预算');
      }
      final checked = response.stream.map((chunk) {
        checkCurrent();
        received += chunk.length;
        if (received > maximumBytes) throw StateError('封面超过下载字节预算');
        return chunk;
      });
      await writeDownloadStreamFile(
          target: file,
          stream: checked,
          expectedLength: response.expectedTotalBytes,
          checkCancelled: checkCurrent,
          onChunk: task.onData);
      checkCurrent();
      await registerLocalCoverSource(identity, file.parent.path, file.path);
    } catch (_) {
      checkCurrent();
      rethrow;
    } finally {
      await response?.cancel?.call();
      task._imageAborts.remove(abort);
      abort.abort();
    }
  }

  @visibleForTesting
  Future<void> downloadCoverForTesting(
          OnlineDownloadTask task, String url, File file,
          {Map<String, String> headers = const {}}) =>
      _downloadCover(task, url, file, headers: headers);

  /// [detectEhLimitPage] 为 true 时（仅 EH 链路传），响应头 Content-Type 为 text/html
  /// 或状态码非 2xx（509 配额耗尽等）即抛 [_EhImageLimitReachedException]，且不进本
  /// 函数的同 URL 重试——换节点由调用方（`_runEhentaiTask`）用 nl 处理。
  Future<void> _downloadFile(
    OnlineDownloadTask task,
    String url,
    File file, {
    Map<String, String>? headers,
    bool detectEhLimitPage = false,
  }) async {
    _throwIfCancelled(task);
    if (await file.exists() && await file.length() > 0) {
      return;
    }
    await file.parent.create(recursive: true);

    var attempt = 0;
    while (true) {
      attempt++;
      try {
        await _downloadFileOnce(task, url, file,
            headers: headers, detectEhLimitPage: detectEhLimitPage);
        return;
      } catch (error) {
        _throwIfCancelled(task);
        // 509 限流页：URL 本身已失效，重试同一 URL 只会再拿到 html，直接交给
        // 上层换 CDN 节点。
        if (error is _EhImageLimitReachedException) rethrow;
        if (attempt >= 3) rethrow;
        final msg = error.toString();
        final retryable = error is TimeoutException ||
            msg.contains('HandshakeException') ||
            msg.contains('Connection reset') ||
            msg.contains('SocketException') ||
            msg.contains('Connection terminated') ||
            msg.contains('连接超时') ||
            msg.contains('stream timeout');
        if (!retryable) rethrow;
        LogManager.addLog(
          LogLevel.warning,
          'OnlineDownload',
          'Retrying file ($attempt/3): $url\n$msg',
        );
        await Future<void>.delayed(const Duration(seconds: 2));
      }
    }
  }

  Future<void> _downloadFileOnce(
    OnlineDownloadTask task,
    String url,
    File file, {
    Map<String, String>? headers,
    bool detectEhLimitPage = false,
  }) async {
    // ehgt.org 3 并发闸：acquireEhgtSlot/releaseEhgtSlot 内部会先判断 url 是否
    // 指向 ehgt.org/s.exhentai.org，非该域名直接空操作返回，故对 picacg/jm/
    // nhentai 的下载请求无影响；真实图片字节下载请求接入这个闸后，下载链路取消
    // 试探性 GET，一张图只占一个配额槽。
    await EhNetwork().acquireEhgtSlot(url);
    // 共享下载 dio：复用底层 HttpClient 连接池 / keep-alive，避免每张图都重新
    // TLS 握手。options 仅首次调用生效，值必须与 EhNetwork.sharedDownloadBaseOptions()
    // 一致（同一单例，谁先初始化都得到同样配置）。CancelToken 与进度回调仍是
    // per-request 参数，不受共享实例影响。
    final dio = _imageDio ??
        sharedDownloadDio(options: EhNetwork.sharedDownloadBaseOptions());
    final cancelToken = CancelToken();
    task.addToken(cancelToken);
    try {
      final response = await dio.get<ResponseBody>(
        url,
        cancelToken: cancelToken,
        options: Options(
          headers: headers,
          responseType: ResponseType.stream,
          sendTimeout: const Duration(seconds: 15),
          receiveTimeout: const Duration(seconds: 30),
          // EH 链路放开状态码校验：dio 默认只放行 2xx，509（H@H 配额耗尽）会在拿到
          // ResponseBody 之前就抛 DioException.badResponse，下面的判定块根本执行不
          // 到，该页会被当成不可重试错误直接失败——旧预检链路对这类响应是会换节点
          // 的。放开后由下面统一把「非 2xx」也判成限流/失效节点，交给 nl 换节点重试。
          // null 即沿用 BaseOptions 上的默认校验（只放行 2xx），非 EH 链路行为不变。
          validateStatus: detectEhLimitPage ? (_) => true : null,
        ),
      );
      _throwIfCancelled(task);
      final body = response.data;
      if (body == null) {
        throw Exception('Empty image response: $url');
      }
      if (detectEhLimitPage) {
        // 509 判定挪到真实下载这一次请求上：响应头就够判，不必读字节，判据与旧
        // EhNetwork._verifyImageReachable 一致（它对任何请求异常——含非 2xx 抛出的
        // DioException——都会换节点重试，故这里把状态码型失败也算进去）。在
        // openWrite 之前抛出，保证 html/错误页永远不会被写成图片文件。
        final status = response.statusCode ?? 0;
        final contentType = body.headers['Content-Type']?[0] ??
            body.headers['content-type']?[0];
        final badStatus = status < 200 || status >= 300;
        final isHtml =
            contentType != null && contentType.startsWith('text/html');
        if (badStatus || isHtml) {
          // 509 页只有几百字节，读完丢弃让连接正常归还连接池。不能用
          // CancelToken.cancel：它与 receiveTimeout 定时器竞态，会复现
          // "Bad state: Cannot add event after closing"（见第十四轮计划 10）。
          try {
            await body.stream.drain<void>().timeout(const Duration(seconds: 5));
          } catch (_) {
            // 丢弃失败不影响判定结果。
          }
          throw _EhImageLimitReachedException(
            url,
            badStatus ? 'HTTP $status' : 'content-type $contentType',
          );
        }
      }
      final encoding = response.headers.value('content-encoding');
      await writeDownloadStreamFile(
        target: file,
        stream: body.stream.timeout(
          const Duration(seconds: 20),
          onTimeout: (_) => throw TimeoutException('stream timeout'),
        ),
        checkCancelled: () => _throwIfCancelled(task),
        onChunk: task.onData,
        // Content-Length describes encoded bytes, not an auto-decoded stream.
        expectedLength: encoding == null || encoding == 'identity'
            ? int.tryParse(response.headers.value('content-length') ?? '')
            : null,
      );
    } finally {
      task.removeToken(cancelToken);
      EhNetwork().releaseEhgtSlot(url);
    }
  }

  void _throwIfCancelled(OnlineDownloadTask task) {
    if (task.cancelled || task.paused || task.waitingForNetwork) {
      throw const _OnlineDownloadCancelled();
    }
  }

  /// 003：四处同构 catch 的唯一出口——判断本次 `_OnlineDownloadCancelled`
  /// 是否**应当把任务置为终态 cancelled**。
  ///
  /// `_OnlineDownloadCancelled` 有三种触发源，语义完全不同：
  /// 1. **用户暂停**（`task.paused`，含后台全局暂停）→ 不是取消，任务必须留在列表里；
  /// 2. **等网络**（`task.waitingForNetwork`）→ 更不是取消，网络回来要自动续；
  /// 3. **用户取消 / 批量移除**（`task.cancelled`，显式操作）→ `cancel()` 已经置过位，
  ///    这里无需重复，也不是本方法的职责。
  ///
  /// 「用户暂停 → 立即点继续 → 收尾」是本缺陷的竞态窗口：`resumeOne` 会在任务
  /// 真正收尾前把 `paused` / `waitingForNetwork` 清掉，于是旧实现读到的是
  /// 「都没置位」，误判成第 3 类并置 `cancelled = true`。
  ///
  /// [runPauseEpoch] 是**本次运行开始时**对 `task.pauseEpoch` 的快照。只要两者不等，
  /// 说明这一趟运行期间发生过暂停（暂停凭据只增不减、resume 不清），无论此刻
  /// `paused` 被清成了什么，都**不能**判为取消。反之快照相等且两个瞬时标志也为空，
  /// 才是真正的取消语义。
  bool _shouldCancelAfterInterrupt(OnlineDownloadTask task, int runPauseEpoch) {
    if (task.cancelled) return false; // 显式取消已置位，不重复
    if (task.paused || task.waitingForNetwork) return false; // 暂停 / 等网络
    if (runPauseEpoch != task.pauseEpoch) return false; // 运行期间暂停过
    return true;
  }

  /// 003：四处同构 catch 的统一处理体（ehentai / nhentai / pixiv / chapter）。
  ///
  /// 抽出来的收益是**唯一判定源**：四处原本各写一遍 `if (!task.paused &&
  /// !task.waitingForNetwork) task.cancelled = true;`，任何一处漏改就重新分叉。
  void _settleTaskInterruption(OnlineDownloadTask task, int runPauseEpoch) {
    if (!_shouldCancelAfterInterrupt(task, runPauseEpoch)) return;
    task.cancelled = true;
  }

  /// 003 测试钩子：读出「本次运行开始时」应当快照的暂停凭据。
  ///
  /// 真机复现需要「下载进行中 → 暂停 → 立即继续 → 收尾」的时序，在单测里
  /// 无法驱动真实网络，因此把「快照 → 收尾判定」这条纯逻辑链单独暴露：
  /// 测试先取快照，再制造暂停/继续，最后用同一个快照调
  /// [_settleTaskInterruption] 断言结果。钩子只读、不改状态。
  @visibleForTesting
  int pauseEpochSnapshotFor(OnlineDownloadTask task) => task.pauseEpoch;

  /// 003 测试钩子：以给定快照走一遍收尾判定（等价于 runner catch 的出口）。
  @visibleForTesting
  void settleInterruptionForTest(OnlineDownloadTask task, int runPauseEpoch) =>
      _settleTaskInterruption(task, runPauseEpoch);

  /// 续传兜底：判断第 [page] 页是否已经真实落盘（任一已知扩展名、非空文件）。
  /// 用于并发改造后跳过已完成页而不发起 getEhImageUrl 网络请求，
  /// 同时不依赖 currentPage 数值本身语义（暂停瞬间的计数可能与实际落盘不完全一致）。
  bool _ehPageFileExists(Directory root, int page) {
    for (final ext in const ['.jpg', '.png', '.webp', '.jpeg']) {
      final file = File('${root.path}${Platform.pathSeparator}$page$ext');
      if (file.existsSync() && file.lengthSync() > 0) {
        return true;
      }
    }
    return false;
  }

  String _safeName(String value) {
    var name = value.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    // 240 字节上限：留出去重后缀余量；与 download.dart _DownloadDb.sanitizeFileName 保持同一上限
    while (utf8.encode(name).length > 240) {
      name = name.substring(0, name.length - 1);
    }
    return name;
  }

  String _imageExtension(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
    if (path.endsWith('.png')) return '.png';
    if (path.endsWith('.webp')) return '.webp';
    if (path.endsWith('.jpeg')) return '.jpg';
    return '.jpg';
  }

  double _directoryMb(Directory dir) {
    var bytes = 0;
    if (!dir.existsSync()) {
      return 0;
    }
    for (final entity in dir.listSync(recursive: true)) {
      if (entity is File) {
        bytes += entity.lengthSync();
      }
    }
    return bytes / 1024 / 1024;
  }

  // ── 持久化 ──────────────────────────────────────────────

  Future<void> _queueSaveTail = Future<void>.value();

  String _queueFilePath(String rootPath) =>
      '$rootPath${Platform.pathSeparator}download_queue.json';

  Future<void> _saveQueue({bool requireSuccess = false}) {
    final next = _queueSaveTail.then((_) => _saveQueueNow(requireSuccess));
    _queueSaveTail = next.catchError((Object _) {});
    return next;
  }

  Future<void> _saveQueueNow(bool requireSuccess) async {
    try {
      // hold 时只允许无关条目变化：相关条目/状态必须与锁定快照逐字节一致。
      _ensurePixivMergeQueueSnapshotUnchanged();
      final rootPath = await _defaultOnlineDownloadRoot();
      await Directory(rootPath).create(recursive: true);
      // 003：写盘过滤。
      //
      // 旧实现是 `!t.completed && !t.cancelled`，把**所有** cancelled 任务整条
      // 排除——这是「重启丢条目」的直接原因：任务被误判为取消后，下一次
      // `_saveQueue()`（catch 的 finally 里就有一次）就把它从 JSON 里抹掉了。
      //
      // 现在的规则：`completed` 永不写盘（完成即出队，由 clearFinished 统一清理，
      // 所以这里不写不会丢数据）；`cancelled` 只在**尚有可恢复进度**时写盘
      // （见 [hasRecoverableProgress]）。这样：
      // - 被误置取消的任务 → 条目留在文件里，重启后仍在列表里；
      // - 用户对**未开始的**任务显式取消/批量移除 → 不写盘，队列文件不膨胀
      //   （显式取消一条已下了一半的任务仍会留档，这是刻意的：进度有真实价值）。
      final persistedTasks = _tasks.values
          .where((t) => !t.completed && _shouldPersist(t))
          .toList();
      final pending = persistedTasks.map(_queueEntryForTask).toList();
      final json = jsonEncode(pending);
      final path = _queueFilePath(rootPath);
      final tmp = File('$path.tmp');
      await tmp.writeAsString(json, flush: true);
      await tmp.rename(path);
      await _publishQueueCoverOwners(path, persistedTasks);
    } catch (e, s) {
      LogManager.addLog(
          LogLevel.warning, 'OnlineDownload', 'saveQueue error: $e\n$s');
      if (requireSuccess) rethrow;
    }
  }

  Map<String, dynamic> _queueEntryForTask(OnlineDownloadTask t) {
      if (t.isDeclarative) {
        return {
          'sourceKey': t.sourceKey,
          'taskType': 'declarative-v1',
          'installationId': t._installationId,
          'definitionRevision': t._definitionRevision,
          'detail': t._declarativeDetail!.toJson(),
          ..._chapterQueueFields(t),
          'currentEp': t.currentEp,
          'paused': t.paused
        };
      } else if (t.isJsSource) {
        // JS 源：与 declarative-v1 同形态（快照 + 章节游标），但没有
        // installationId / revision —— 源 key 即安装身份。
        return {
          'sourceKey': t.sourceKey,
          'taskType': 'js-v1',
          'sourceName': t._jsSourceName,
          // 封面请求头随队列落盘：重启后队列页仍能显示防盗链源的封面。
          // 只存展示必需的少量头部，见 [_jsQueueCoverHeaders]。
          'coverHeaders': _jsQueueCoverHeaders(t._jsCoverHeaders),
          'detail': _jsDetailToQueueJson(t.jsDetail),
          ..._chapterQueueFields(t),
          'currentEp': t.currentEp,
          'paused': t.paused
        };
      } else if (t.sourceKey == 'jm') {
        return {
          'sourceKey': 'jm',
          'jmJson': _jmComicInfoToQueueJson(t._jmInfo!),
          'jmImageEncoding': t.jmImageEncoding.value,
          'jmRecombineMemoryLimit': t.jmRecombineMemoryLimit.value,
          ..._chapterQueueFields(t),
          'currentEp': t.currentEp,
          'paused': t.paused,
        };
      } else if (t.sourceKey == 'ehentai') {
        return {
          'sourceKey': 'ehentai',
          'galleryJson': t._gallery!.toJson(),
          'currentPage': t.currentPage,
          'paused': t.paused,
          'downloadType': t.downloadType,
          // 磁力任务三字段（可空，向后兼容；旧版本忽略）。
          'magnetUri': t.magnetUri,
          'torrentInfoHash': t.torrentInfoHash,
          'torrentName': t.torrentName,
          // 003：无章节源的 `error` / `cancelled` 必须显式落盘。
          // 它们不走 _chapterQueueFields（那条路径才写这两个字段），
          // 过去因此完全丢失——重启后「出错」退化成「暂停」、
          // 「被取消」干脆整条消失。
          'error': t.error,
          'cancelled': t.cancelled,
        };
      } else if (t.sourceKey == 'nhentai') {
        return {
          'sourceKey': 'nhentai',
          'nhentaiJson': t._nhentaiComic!.toMap(),
          'currentPage': t.currentPage,
          'paused': t.paused,
          'error': t.error,
          'cancelled': t.cancelled,
        };
      } else if (t.sourceKey == 'pixiv') {
        // Pixiv：无章节，只需页码游标。
        return {
          'sourceKey': 'pixiv',
          'pixivJson': _pixivInfoToQueueJson(t._pixivInfo!),
          'target': t.pixivTarget,
          'baseName': t.pixivBaseName,
          'operationId': t.pixivOperationId,
          'currentPage': t.currentPage,
          'paused': t.paused,
          'error': t.error,
          'cancelled': t.cancelled,
        };
      } else if (t.sourceKey == 'Komiic') {
        // Komiic：有章节，需要章节游标（与 jm 同形态）。
        return {
          'sourceKey': 'Komiic',
          'komiicJson': _komiicInfoToQueueJson(t._komiicInfo!),
          ..._chapterQueueFields(t),
          'currentEp': t.currentEp,
          'paused': t.paused,
        };
      } else {
        return {
          'sourceKey': 'picacg',
          'comicJson': t._comic!.toQueueJson(),
          ..._chapterQueueFields(t),
          'currentEp': t.currentEp,
          'paused': t.paused,
        };
      }

  }

  /// 003：任务是否参与写盘。
  ///
  /// `completed` 由调用方先过滤（见 `_saveQueueNow`）。这里只回答
  /// 「这条 cancelled 任务值不值得留档」：有可恢复进度的留，没有的丢。
  /// 非取消任务一律留。
  bool _shouldPersist(OnlineDownloadTask task) =>
      !task.cancelled || task.hasRecoverableProgress;

  Future<void> _publishQueueCoverOwners(
          String path, Iterable<OnlineDownloadTask> tasks,
          {bool failed = false, bool missing = false}) async {
    if (_pixivMergeActive) {
      try {
        PixivLibraryMergeGate.ensureWritersAllowed(path,
            operation: 'publishQueueCoverOwners');
      } on PixivLibraryMergeBlocked {
        // 合并期间不发布/不删既有队列封面 owner 记录；读取照常。
        return;
      }
    }
    await synchronizeOnlineDownloadCoverOwners(
        path,
        tasks.map((task) => (
              sourceKey: task.sourceKey,
              workId: task.isDeclarative
                  ? task._declarativeDetail!.id
                  : task.isJsSource
                      ? task.jsDetail.id
                      : task.taskId,
              ownerId: task.id,
              installationId: task._installationId,
            )),
        failed: failed,
        missing: missing);
  }

  Map<String, dynamic> _chapterQueueFields(OnlineDownloadTask task) => {
        'chapterIndexes': task.requestedChapters,
        'completedChapters': task.completedChapters.toList()..sort(),
        'chapterPageCounts': {
          for (final entry in task.chapterPageCounts.entries)
            '${entry.key}': entry.value
        },
        'chapterRoot': task.chapterRoot,
        'chapterDirectory': task.chapterDirectory,
        'chapterRecordId': task.chapterRecordId,
        if (task._chapterResumeInitialized)
          'chapterResume': {
            'version': 1,
            'root': task.chapterRoot,
            'directory': task.chapterDirectory,
            'recordId': task.chapterRecordId,
            'nextIndex': task._chapterResumeIndex,
            'verified': task._chapterVerified.toList()..sort(),
            'verificationPending': task._chapterVerificationPending.toList()
              ..sort(),
            'preserved': task._chapterPreserved.toList()..sort(),
            'pageBytes': {
              for (final entry in task._chapterBytes.entries)
                '${entry.key}': entry.value,
            },
            'legacySizeBytes': task._chapterLegacySizeBytes,
            'coverBytes': task._chapterCoverBytes,
          },
        'error': task.error,
        // 003：`cancelled` 必须落盘，否则「被误判取消」的任务重启后读回来是
        // 「暂停」而不是「取消」——语义与状态图标都会漂移。
        'cancelled': task.cancelled,
      };

  void _restoreChapterQueueFields(OnlineDownloadTask task, Map item) {
    if (task.sourceKey == 'jm') {
      // A legacy queue predates the download choice and always used PNG.
      task.jmImageEncoding =
          JmDownloadImageEncoding.parse(item['jmImageEncoding']);
      // 056：无论字段是否存在都 parse —— 缺失/非法一律 128（不能沿用当前设置）。
      task.jmRecombineMemoryLimit =
          parseJmRecombineMemoryLimit(item['jmRecombineMemoryLimit']);
    }
    final selection = item['chapterIndexes'];
    task.chapterIndexes = normalizeChapterIndexes(
        selection == null ? null : List<int>.from(selection as List),
        task.totalEps);
    final completed = item['completedChapters'];
    if (completed is List) {
      task.completedChapters.addAll(List<int>.from(completed)
          .where((index) => index >= 0 && index < task.totalEps));
    }
    final counts = item['chapterPageCounts'];
    if (counts is Map) {
      for (final entry in counts.entries) {
        final index = int.tryParse(entry.key.toString());
        final count = int.tryParse(entry.value.toString());
        if (index != null && count != null && count > 0) {
          task.chapterPageCounts[index] = count;
        }
      }
    }
    task.chapterRoot = item['chapterRoot'] as String?;
    task.chapterDirectory = item['chapterDirectory'] as String?;
    task.chapterRecordId = item['chapterRecordId'] as String?;
    task.error = item['error'] as String?;
    final resume = item['chapterResume'];
    if (resume is! Map || resume['version'] != 1) return;
    if (task.chapterRoot == null ||
        !p.isAbsolute(task.chapterRoot!) ||
        task.chapterDirectory == null ||
        task.chapterRecordId == null ||
        resume['root'] != task.chapterRoot ||
        resume['directory'] != task.chapterDirectory ||
        resume['recordId'] != task.chapterRecordId ||
        !p.isWithin(p.normalize(task.chapterRoot!),
            p.normalize(p.join(task.chapterRoot!, task.chapterDirectory!)))) {
      throw const FormatException('章节续传检查点目录无效');
    }
    Set<int> indexes(String key) {
      final raw = resume[key];
      if (raw is! List ||
          raw.any((index) =>
              index is! int || index < 0 || index >= task.totalEps)) {
        throw const FormatException('章节续传检查点序号无效');
      }
      return Set<int>.from(raw);
    }

    final verified = indexes('verified');
    final pending = indexes('verificationPending');
    final preserved = indexes('preserved');
    if (verified.any((index) => task.chapterPageCounts[index] == null) ||
        verified.intersection(pending).isNotEmpty) {
      throw const FormatException('章节续传检查点缺少完整页数');
    }
    final cursor = resume['nextIndex'];
    if (cursor != null &&
        (cursor is! int ||
            cursor < 0 ||
            cursor >= task.totalEps ||
            !task.requestedChapters.contains(cursor))) {
      throw const FormatException('章节续传检查点游标无效');
    }
    final bytes = resume['pageBytes'];
    if (bytes is! Map) throw const FormatException('章节续传大小记录无效');
    for (final entry in bytes.entries) {
      final index = int.tryParse(entry.key.toString());
      if (index == null ||
          index < 0 ||
          index >= task.totalEps ||
          entry.value is! int ||
          (entry.value as int) < 0) {
        throw const FormatException('章节续传大小记录无效');
      }
      task._chapterBytes[index] = entry.value as int;
    }
    if (verified.any((index) => !task._chapterBytes.containsKey(index))) {
      throw const FormatException('章节续传检查点缺少已确认文件大小');
    }
    task._chapterVerified.addAll(verified);
    task._chapterVerificationPending.addAll(pending);
    task._chapterPreserved.addAll(preserved);
    task.completedChapters
      ..clear()
      ..addAll(verified);
    task._chapterResumeIndex = cursor as int?;
    task._chapterLegacySizeBytes = (resume['legacySizeBytes'] as int?) ?? 0;
    task._chapterCoverBytes = (resume['coverBytes'] as int?) ?? 0;
    task._chapterResumeInitialized = true;
  }

  /// 003：把写盘时落下的两个状态字段还原到任务上。
  ///
  /// 调用点**必须**在各自的 `..paused = true` 之后（暂停态由调用方保留，
  /// 这是既有正确行为：重启后不自动开跑）。
  ///
  /// 两件事：
  /// - `error`：出错的任务重启后仍是「出错」而不是退化成「暂停」，
  ///   重试入口才可达（原先只有走 _restoreChapterQueueFields 的章节任务才读它）；
  /// - `cancelled`：被误判取消 / 用户取消但留有进度的任务重启后仍是「取消」，
  ///   状态图标不漂移。
  ///
  /// **不还原 `paused`**：落盘条目里的 `paused` 只表达「写这份文件时该任务的
  /// 暂停位」，而重启后的暂停语义由调用方的 `..paused = true` 决定——重启不自动
  /// 开跑是既有契约（见各分支与 chapter_download_manager_test 的
  /// 「队列恢复...并暂停」用例）。曾试过按 `paused: false` 清位重新排队，结果
  /// 让「文件里恰好写着 false」的历史条目在重启后被自动拉起，违反契约，故移除。
  void _restoreQueueState(OnlineDownloadTask task, Map item) {
    task.error = (item['error'] as String?) ?? task.error;
    if (item['cancelled'] == true) task.cancelled = true;
  }

  Future<void> loadQueue({bool strict = false}) =>
      _awaitQueueLoad(_queueLoading ??= _loadQueue(), strict: strict);

  Future<void> _awaitQueueLoad(Future<void> loading,
      {required bool strict}) async {
    try {
      await loading;
    } catch (_) {
      if (strict) rethrow;
    } finally {
      if (identical(_queueLoading, loading)) _queueLoading = null;
    }
  }

  Future<void> _loadQueue() async {
    var succeeded = false;
    String? ownerQueuePath;
    Object? invalidItem;
    StackTrace? invalidItemStack;
    try {
      final rootPath = await _defaultOnlineDownloadRoot();
      final file = File(_queueFilePath(rootPath));
      ownerQueuePath = file.path;
      if (!await file.exists()) {
        await _publishQueueCoverOwners(file.path, const [], missing: true);
        succeeded = true;
        return;
      }
      final content = await file.readAsString();
      final list = jsonDecode(content) as List;
      for (final item in list) {
        try {
          final sourceKey = item['sourceKey']?.toString() ?? 'picacg';
          if (item['taskType'] == 'declarative-v1') {
            final detail = DeclarativeDetail.fromJson(
                Map<String, dynamic>.from(item['detail'] as Map));
            if (detail.sourceKey != sourceKey) {
              throw const FormatException('任务来源不一致');
            }
            final task = OnlineDownloadTask.declarative(
                detail: detail,
                installationId: item['installationId'] as String,
                revision: item['definitionRevision'] as String)
              ..totalEps = detail.chapters.length
              ..currentEp = (item['currentEp'] as int?) ?? 0
              ..paused = true;
            _restoreChapterQueueFields(task, item as Map);
            _restoreQueueState(task, item);
            if (!DeclarativeSources.isTaskCurrent(
                sourceKey, task._installationId!, task._definitionRevision!)) {
              task.error = '源未安装、停用或修订不一致；进度已保留';
            }
            _tasks[task.id] = task;
          } else if (item['taskType'] == 'js-v1') {
            final detail = _jsDetailFromQueueJson(
                Map<String, dynamic>.from(item['detail'] as Map));
            // 来源必须是 `custom_js_<key>`：否则 `JsSources.index` 查不到，
            // 任务也永远不会被执行；当作坏条目隔离比留成幽灵队列好。
            if (detail.id.isEmpty || jsKeyOfSourceKey(sourceKey) == null) {
              throw const FormatException('JS 下载任务缺少作品或来源标识');
            }
            final task = OnlineDownloadTask.jsSource(
                detail: detail,
                sourceKey: sourceKey,
                sourceName: item['sourceName']?.toString() ?? '')
              // 必须按「有效章节数」恢复：单本漫画（空章节）在队列里是 1 章。
              // 若照抄 `chapters.length`（0），重启后任务会被
              // `normalizeChapterIndexes`/进度计算判成非法，永远跑不起来。
              ..totalEps = _jsEffectiveChapterCount(detail)
              ..currentEp = (item['currentEp'] as int?) ?? 0
              ..paused = true;
            final coverHeaders = item['coverHeaders'];
            if (coverHeaders is Map) {
              task._jsCoverHeaders = {
                for (final entry in coverHeaders.entries)
                  '${entry.key}': '${entry.value}',
              };
            }
            _restoreChapterQueueFields(task, item as Map);
            _restoreQueueState(task, item);
            if (!_jsTaskSourceCurrent(task)) {
              task.error = '源未安装或已停用；进度已保留';
            }
            _tasks[task.id] = task;
          } else if (sourceKey == 'jm') {
            final jmJson = item['jmJson'] as Map;
            final info = _jmComicInfoFromQueueJson(jmJson);
            final key = 'jm${info.id}';
            if (_tasks.containsKey(key)) continue;
            final task = OnlineDownloadTask.jm(jmInfo: info)
              ..totalEps = math.max(1, info.series.length)
              ..currentEp = (item['currentEp'] as int?) ?? 0
              ..paused = true;
            _restoreChapterQueueFields(task, item as Map);
            _restoreQueueState(task, item);
            _tasks[task.id] = task;
          } else if (sourceKey == 'ehentai') {
            final galleryJson = (item['galleryJson'] as Map)
                .map((k, v) => MapEntry(k.toString(), v));
            // Gallery.fromJson 第138行 tag 桶 bug 已在 02 修复。
            final gallery = Gallery.fromJson(galleryJson);
            final key = getGalleryId(gallery.link);
            if (_tasks.containsKey(key)) continue;
            final task = OnlineDownloadTask.ehentai(gallery: gallery)
              ..totalEps = 1
              ..downloadType = (item['downloadType'] as int?) ?? 0
              // 磁力任务用百分比（0-100）；沿用 maxPage 会让重启后
              // 90/200 只显示 45%，必须固定 100。
              ..totalPages = (item['downloadType'] as int? ?? 0) == 3
                  ? 100
                  : int.tryParse(gallery.maxPage) ?? 0
              ..currentPage = (item['currentPage'] as int?) ?? 0
              ..magnetUri = item['magnetUri'] as String?
              ..torrentInfoHash = item['torrentInfoHash'] as String?
              ..torrentName = item['torrentName'] as String?
              ..paused = true;
            _restoreQueueState(task, item);
            // 79 §4.5：旧队列缺三字段或数据损坏时不崩，标记错误并保留任务。
            if (task.downloadType == 3 &&
                ((task.torrentInfoHash ?? '').isEmpty ||
                    (task.magnetUri ?? '').isEmpty)) {
              task.error = _magnetMissingSeedMessage;
            }
            _tasks[task.id] = task;
          } else if (sourceKey == 'nhentai') {
            final nhentaiJson = (item['nhentaiJson'] as Map)
                .map((k, v) => MapEntry(k.toString(), v));
            final comic = NhentaiComic.fromMap(nhentaiJson);
            final key = 'nhentai${comic.id}';
            if (_tasks.containsKey(key)) continue;
            final task = OnlineDownloadTask.nhentai(nhentaiComic: comic)
              ..totalEps = 1
              ..currentPage = (item['currentPage'] as int?) ?? 0
              ..paused = true;
            _restoreQueueState(task, item);
            _tasks[task.id] = task;
          } else if (sourceKey == 'pixiv') {
            final pixivJson = (item['pixivJson'] as Map)
                .map((k, v) => MapEntry(k.toString(), v));
            final info = _pixivInfoFromQueueJson(pixivJson);
            final task = OnlineDownloadTask.pixiv(pixivInfo: info)
              ..pixivTarget = item['target'] is Map
                  ? Map<String, String>.from(item['target'] as Map)
                  : null
              ..pixivBaseName = item['baseName'] as String?
              ..pixivOperationId =
                  item['operationId'] as String? ?? const Uuid().v4()
              ..totalEps = 1
              ..totalPages = info.pageCount
              ..currentPage = (item['currentPage'] as int?) ?? 0
              ..paused = true;
            _restoreQueueState(task, item);
            _tasks[task.id] = task;
          } else if (sourceKey == 'Komiic') {
            final komiicJson = (item['komiicJson'] as Map)
                .map((k, v) => MapEntry(k.toString(), v));
            final info = _komiicInfoFromQueueJson(komiicJson);
            final key = 'komiic${info.id}';
            if (_tasks.containsKey(key)) continue;
            final task = OnlineDownloadTask.komiic(komiicInfo: info)
              ..totalEps = info.chapters.length
              ..currentEp = (item['currentEp'] as int?) ?? 0
              ..paused = true;
            _restoreChapterQueueFields(task, item as Map);
            _restoreQueueState(task, item);
            _tasks[task.id] = task;
          } else if (sourceKey == 'picacg') {
            final comicJson = item['comicJson'] as Map;
            final comic = PicacgComicItem.fromQueueJson(comicJson);
            if (_tasks.containsKey(comic.id)) continue;
            final task = OnlineDownloadTask.picacg(comic: comic)
              ..totalEps = comic.eps.length
              ..currentEp = (item['currentEp'] as int?) ?? 0
              ..paused = true;
            _restoreChapterQueueFields(task, item as Map);
            _restoreQueueState(task, item);
            _tasks[task.id] = task;
          } else {
            throw const FormatException('未知下载来源，拒绝落入 Pica');
          }
        } catch (e, stack) {
          invalidItem ??= e;
          invalidItemStack ??= stack;
          LogManager.addLog(
              LogLevel.warning, 'OnlineDownload', 'loadQueue item error: $e');
        }
      }
      succeeded = invalidItem == null;
      await _publishQueueCoverOwners(file.path, _tasks.values,
          failed: !succeeded);
      _scheduleNext();
      _notify();
      if (invalidItem != null) {
        Error.throwWithStackTrace(invalidItem, invalidItemStack!);
      }
    } catch (e, s) {
      if (ownerQueuePath != null) {
        await _publishQueueCoverOwners(ownerQueuePath, const [], failed: true);
      }
      LogManager.addLog(
          LogLevel.warning, 'OnlineDownload', 'loadQueue error: $e\n$s');
      rethrow;
    } finally {
      _queueLoaded = succeeded;
    }
  }

  void _notify() {
    version.value++;
    final snapshot = DownloadNoticeSnapshot.fromTasks(
      _tasks.values.map((task) => DownloadNoticeTask(
            id: task.id,
            title: task.taskTitle,
            progress: task.progress,
            bytesPerSecond: task.currentSpeed,
            completed: task.completed,
            cancelled: task.cancelled,
            paused: task.paused,
            error: task.error,
          )),
      activeId: _running ? _activeTask?.id : null,
      networkAvailable: _networkAvailable,
    );
    _noticeObserver?.call(snapshot);
    if (_testDownloadRoot != null) return;
    DownloadNotificationController.instance.update(snapshot);
  }

  /// 解析在线下载根。
  ///
  /// [overrideRoot] 非空时**优先**尝试它，探活失败再回退到常规候选 —— Pixiv 用它接
  /// `settings[pixivDownloadDirSettingIndex]`（专属下载目录）。选择"回退"而不是"直接抛错"，是为了让
  /// "用户填了一个当前不可写的路径"不至于把下载整个卡死：会落到主根并在日志留痕。
  Future<String> _resolveOnlineDownloadRoot({String? overrideRoot}) async {
    if (_testDownloadRoot != null) {
      _ensurePixivMergeWritableRoot(_testDownloadRoot!, '解析在线下载根');
      await Directory(_testDownloadRoot!).create(recursive: true);
      _openDownloadDb(_testDownloadRoot!).dispose();
      return _testDownloadRoot!;
    }
    final configured =
        effectiveConfiguredDownloadRoot(appdata.settings[22]);
    final fallbackRoot = await _defaultOnlineDownloadRoot();
    final candidates = <String>[
      if (overrideRoot != null && overrideRoot.trim().isNotEmpty)
        overrideRoot.trim(),
      if (configured.isNotEmpty) configured,
      fallbackRoot,
    ];
    Object? lastError;
    for (final root in candidates.toSet()) {
      // 被合并冻结的根不得借“回退到可用根”被重定向：直接中止（不 fallback）。
      _ensurePixivMergeWritableRoot(root, '解析在线下载根');
      try {
        await Directory(root).create(recursive: true);
        _openDownloadDb(root).dispose();
        LogManager.addLog(
          LogLevel.info,
          'OnlineDownload',
          'Using download root: $root',
        );
        return root;
      } catch (error, stackTrace) {
        lastError = error;
        LogManager.addLog(
          LogLevel.warning,
          'OnlineDownload',
          'Download root unavailable: $root\n$error\n$stackTrace',
        );
      }
    }
    throw Exception('在线下载目录不可用: $lastError');
  }

  Future<String> _defaultOnlineDownloadRoot() async {
    if (_testDownloadRoot != null) return _testDownloadRoot!;
    final root = await defaultDownloadRoot();
    _pixivMergeResolvedDefaultRoot = root;
    return root;
  }

  /// 所有参与"已下载"读取的在线下载根。
  ///
  /// 之前这里是**两处各自内联**拼 `{_defaultOnlineDownloadRoot(), settings[22]}`；
  /// 加入 Pixiv 专属目录（`settings[pixivDownloadDirSettingIndex]`）后必须集中到一处 —— 否则下次再添一个根
  /// 还会漏，而"漏"的表现是**下载成功、但列表里一条都看不到**，不报错、最难排查。
  ///
  /// `settings[pixivDownloadDirSettingIndex]` 为空时**不再**让 Pixiv 跟随默认根：36 号起它有自己的默认位置
  /// （`<数据目录>/download_pixiv`），见 `effectivePixivDownloadRoot()`。
  Future<Set<String>> _effectiveDownloadRoots() async {
    return {
      ...effectiveDownloadRootsFrom(
          defaultRoot: await _defaultOnlineDownloadRoot(),
          configuredRoot: effectiveConfiguredDownloadRoot(appdata.settings[22]),
          pixivRoot: effectivePixivDownloadRoot()),
      for (final root in pixivLibraryRoots(effectivePixivDownloadRoot()))
        ...PixivLibrary(root).folders().map((f) => f.path)
    };
  }

  /// [_effectiveDownloadRoots] 的**纯函数内核**：把"读设置"与"算集合"分开，
  /// 让根集合的取舍规则可以直接单测，不必构造 path_provider 与真实目录。
  ///
  /// 规则：默认根**恒在**；`settings[22]` 与 `settings[pixivDownloadDirSettingIndex]` 非空（去空白后）才加入；
  /// 重复值由 Set 天然合并（三个根指向同一目录是合法配置，不该产生重复条目）。
  static Set<String> effectiveDownloadRootsFrom({
    required String defaultRoot,
    required String configuredRoot,
    required String pixivRoot,
  }) {
    final roots = <String>{defaultRoot};
    final configured = configuredRoot.trim();
    if (configured.isNotEmpty) {
      roots.add(configured);
    }
    final pixiv = pixivRoot.trim();
    if (pixiv.isNotEmpty) {
      roots.add(pixiv);
    }
    return roots;
  }

  Future<void> _upsertDownloadRecord({
    required String rootPath,
    required DownloadedItem item,
    required String directory,
    Map<int, int>? chapterPageCounts,
    Map<int, int>? chapterPageBytes,
  }) async {
    _ensurePixivMergeWritableRoot(rootPath, '写入下载记录');
    final db = _openDownloadDb(rootPath);
    try {
      db.execute('''
        insert or replace into download
        values (?,?,?,?,?,?,?)
      ''', [
        item.id,
        item.name,
        _onlineDownloadRecordSubtitle(item),
        (item.time ?? DateTime.now()).millisecondsSinceEpoch,
        directory,
        item.comicSize,
        jsonEncode({
          ...item.toJson(),
          if (chapterPageCounts != null)
            'chapterPageCounts': {
              for (final entry in chapterPageCounts.entries)
                '${entry.key}': entry.value,
            },
          if (chapterPageBytes != null)
            'chapterPageBytes': {
              for (final entry in chapterPageBytes.entries)
                '${entry.key}': entry.value,
            },
        }),
      ]);

      // 验证记录确实写入（防止只读 db 静默失败）
      final check = db
          .select('select count(*) as c from download where id = ?', [item.id]);
      final count = check.isNotEmpty ? (check.first['c'] as int?) ?? 0 : 0;
      if (count == 0) {
        throw Exception(
          '下载记录写入失败：数据库未保存该条目 (id=${item.id})。\n'
          '数据库可能为只读，请检查文件权限：\n'
          '$rootPath${Platform.pathSeparator}download.db',
        );
      }
      await synchronizeDownloadDatabaseCoverOwners(db, rootPath);
    } finally {
      db.dispose();
    }
    await LocalLibraryManager().registerDownloadedCover(item,
        rootPath: rootPath, directory: directory);
    // Tag collection is derived work, not part of the durable download record.
    // Start on the next event turn so completion/queue notifications can run
    // first, and never hold this DB open while a translation asset is loading.
    unawaited(Future<void>(
        () => _observeUntranslatedTags([item], context: 'download')));
  }

  Database _openDownloadDb(String rootPath) =>
      PixivLibrary.openDownloads(rootPath);

  /// JS 队列序列化：只保留恢复下载与写入已下载记录**必需**的字段。
  ///
  /// 为什么不存整个 `JsComicDetail`：`description` / `recommendation` /
  /// `tagCategories` / 点赞评论 / `maxPage` 只服务详情页展示，队列文件（可能长期
  /// 留档）存它们既占体积，又会在源升级后变成与源不一致的过期快照。详情页会
  /// 重新拉完整数据，队列只需要「作品身份 + 列表展示字段 + 章节顺序」。
  ///
  /// ⚠️ `chapters` 的**顺序必须保留**：下载序号（0-based `chapterIndexes`）是按
  /// `chapters.keys` 的顺序定义的，`jsonEncode` / `jsonDecode` 对 Map 保持插入
  /// 顺序，所以这里不能再排序或去重。
  /// 队列落盘时保留的 JS 封面请求头。
  ///
  /// 为什么**丢掉** `cookie` / `authorization` 一类凭据：队列文件在用户的下载
  /// 目录里，是普通 JSON 明文；封面只需要 Referer / User-Agent 这类公开展示头
  /// 就能过防盗链。凭据应由源运行时在请求时自行带上（`Network` 走源自己的
  /// CookieJar），不该被复制到一份无人管理的文件里。
  static Map<String, String> _jsQueueCoverHeaders(Map<String, String> headers) =>
      {
        for (final entry in headers.entries)
          if (!const {
            'cookie',
            'authorization',
            'proxy-authorization',
            'x-api-key',
          }.contains(entry.key.toLowerCase()))
            entry.key: entry.value,
      };

  static Map<String, dynamic> _jsDetailToQueueJson(JsComicDetail detail) => {
        'id': detail.id,
        'title': detail.title,
        'subTitle': detail.subTitle,
        'cover': detail.cover,
        'uploader': detail.uploader,
        'tags': detail.tags,
        'chapters': {
          for (final entry in detail.chapters.entries) entry.key: entry.value,
        },
      };

  static JsComicDetail _jsDetailFromQueueJson(Map json) {
    String text(Object? value) => value == null ? '' : '$value';
    final rawChapters = json['chapters'];
    final chapters = <String, String>{};
    if (rawChapters is Map) {
      for (final entry in rawChapters.entries) {
        final id = text(entry.key);
        // 空章节 id 无法定位 `comic.loadEp`：丢掉它比留一条永远失败的章节好，
        // 与 UI 侧跳过脏数据（`_episodeGroups`）同口径。
        if (id.isEmpty) continue;
        chapters[id] = text(entry.value);
      }
    }
    final rawTags = json['tags'];
    final rawUploader = text(json['uploader']);
    return JsComicDetail(
      id: text(json['id']),
      title: text(json['title']),
      subTitle: text(json['subTitle']),
      cover: text(json['cover']),
      // 旧队列 JSON 没有 uploader 键：空串视同缺失（`JsComicDetail.uploader`
      // 的语义与 `jsDetailFromMap` 一致：空串 → null），下载记录写 ''。
      uploader: rawUploader.isEmpty ? null : rawUploader,
      tags: rawTags is List ? [for (final tag in rawTags) '$tag'] : const [],
      chapters: chapters,
    );
  }

  static Map<String, dynamic> _jmComicInfoToQueueJson(JmComicInfo info) => {
        'id': info.id,
        'title': info.title,
        'authors': info.authors,
        'description': info.description,
        'tags': info.tags,
        'works': info.works,
        'epNames': info.epNames,
        'series': {
          for (final e in info.series.entries) e.key.toString(): e.value,
        },
        'coverUrl': info.coverUrl,
      };

  static JmComicInfo _jmComicInfoFromQueueJson(Map json) {
    final series = <int, String>{};
    final rawSeries = (json['series'] as Map?) ?? {};
    for (final e in rawSeries.entries) {
      final k = int.tryParse(e.key.toString());
      if (k != null) series[k] = e.value.toString();
    }
    final epNames =
        (json['epNames'] as List?)?.map((e) => e.toString()).toList() ?? [];
    if (series.isEmpty) {
      series[1] = json['id'].toString();
      if (epNames.isEmpty) epNames.add('第1章');
    }
    return JmComicInfo(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      authors:
          (json['authors'] as List?)?.map((e) => e.toString()).toList() ?? [],
      description: json['description']?.toString() ?? '',
      likes: 0,
      views: 0,
      comments: 0,
      tags: (json['tags'] as List?)?.map((e) => e.toString()).toList() ?? [],
      works: (json['works'] as List?)?.map((e) => e.toString()).toList() ?? [],
      actors:
          (json['actors'] as List?)?.map((e) => e.toString()).toList() ?? [],
      series: series,
      epNames: epNames,
      isFavourite: false,
      isLiked: false,
      coverUrl: json['coverUrl']?.toString() ?? '',
      relatedComics: const [],
    );
  }

  /// Pixiv 队列序列化：只保留恢复下载所需的字段。
  ///
  /// 不存 `description` / `isOriginal` / 时间等展示字段 —— 队列文件只用于
  /// 「重启后续传」，详情页会重新拉完整信息。
  static Map<String, dynamic> _pixivInfoToQueueJson(PixivComicInfo info) => {
        'id': info.id,
        'title': info.title,
        'author': info.author,
        'authorId': info.authorId,
        'coverUrl': info.coverUrl,
        'tags': info.tags,
        'pageCount': info.pageCount,
        'illustType': info.illustType,
      };

  static PixivComicInfo _pixivInfoFromQueueJson(Map json) {
    return PixivComicInfo(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      author: json['author']?.toString() ?? '',
      authorId: json['authorId']?.toString() ?? '',
      coverUrl: json['coverUrl']?.toString() ?? '',
      tags: (json['tags'] as List?)?.map((e) => e.toString()).toList() ??
          const <String>[],
      description: '',
      pageCount: (json['pageCount'] as num?)?.toInt() ?? 0,
      illustType: (json['illustType'] as num?)?.toInt() ?? 0,
      likeCount: 0,
      viewCount: 0,
      width: 0,
      height: 0,
      isOriginal: false,
      createDate: '',
      uploadDate: '',
      userId: json['authorId']?.toString() ?? '',
    );
  }

  /// Komiic 队列序列化：**必须保留 chapters**（有章节源靠它恢复逐章续传）。
  static Map<String, dynamic> _komiicInfoToQueueJson(KomiicComicInfo info) => {
        'id': info.id,
        'title': info.title,
        'coverUrl': info.coverUrl,
        'authors': info.authors,
        'tags': info.tags,
        'chapters': info.chapters
            .map((chapter) => <String, dynamic>{
                  'id': chapter.id,
                  'serial': chapter.serial,
                  'type': chapter.type,
                  'size': chapter.size,
                  'dateUpdated': chapter.dateUpdated,
                })
            .toList(),
      };

  static KomiicComicInfo _komiicInfoFromQueueJson(Map json) {
    final rawChapters = (json['chapters'] as List?) ?? const <dynamic>[];
    final chapters = <KomiicChapter>[];
    for (final raw in rawChapters) {
      if (raw is! Map) continue;
      chapters.add(KomiicChapter(
        id: raw['id']?.toString() ?? '',
        serial: raw['serial']?.toString() ?? '',
        type: raw['type']?.toString() ?? 'chapter',
        size: (raw['size'] as num?)?.toInt(),
        dateUpdated: raw['dateUpdated']?.toString() ?? '',
      ));
    }
    return KomiicComicInfo(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      coverUrl: json['coverUrl']?.toString() ?? '',
      authors: (json['authors'] as List?)?.map((e) => e.toString()).toList() ??
          const <String>[],
      tags: (json['tags'] as List?)?.map((e) => e.toString()).toList() ??
          const [],
      description: '',
      status: '',
      year: '',
      updateTime: '',
      views: 0,
      monthViews: 0,
      favoriteCount: 0,
      chapters: chapters,
      recommendations: const [],
    );
  }

  /// 将旧式（纯ID）文件夹名修正为新式（标题），同步更新 DB 的 directory 字段。
  /// 返回 (fixed, failed, skipped) 三元组。
  Future<({int fixed, int failed, int skipped})> fixDirectoryNames() async {
    int fixed = 0, failed = 0, skipped = 0;
    final roots = await _effectiveDownloadRoots();
    for (final root in roots) {
      if (_pixivMergePathBlocked(root)) {
        throw PixivLibraryMergeBlocked(
          'Pixiv 库正在合并，暂不能修复相关下载根的文件名：$root',
          path: root,
          operation: 'fixDirectoryNames',
          reason: 'merge-related-root',
        );
      }
    }

    for (final root in roots) {
      final dbPath = '$root${Platform.pathSeparator}download.db';
      if (!File(dbPath).existsSync()) continue;
      Database? db;
      try {
        db = sqlite3.open(dbPath);
        final rows = db
            .select('select id, title, directory, json from download;')
            .toList();
        for (final row in rows) {
          final id = row['id']?.toString() ?? '';
          final title = row['title']?.toString() ?? '';
          final oldDir = row['directory']?.toString() ?? '';
          if (id.isEmpty || title.isEmpty) {
            skipped++;
            continue;
          }
          // 本工具**只处理哔咔（picacg）的记录**（用户明确要求）。
          //
          // 它的由来：V1.9.32 引入 picacg 全链路时，那个源的下载目录名是
          // **纯作品 id**，于是配了这个"改成标题"的补救工具。其它来源
          //（jm / ehentai / nhentai / pixiv）从落地起就用标题或命名模板，
          // **从来没有这个问题** —— 对它们生效只会造成意外改名：
          // 例如把 Pixiv 的 `{author}_{title}_{id}_{pages}` 压成纯标题，
          // 一口气丢掉 author / id / pages 三段信息。
          //
          // 判据用 `json` 里的 `sourceKey`（与本地库的分派同口径，见
          // `local_library_static.dart` 的 `_downloadSourceKeyFor`），
          // **不靠 id 前缀猜** —— 猜错的后果是对别的源做了写盘改名。
          if (_sourceKeyOfDownloadRow(row['json']?.toString()) != 'picacg') {
            skipped++;
            continue;
          }
          final expectedDir = _safeName(title);
          if (oldDir == expectedDir) {
            skipped++;
            continue;
          }
          final oldPath = Directory('$root${Platform.pathSeparator}$oldDir');
          final newPath =
              Directory('$root${Platform.pathSeparator}$expectedDir');
          if (!oldPath.existsSync()) {
            // 源目录不存在时**必须确认目标目录真的在**才允许改 DB。
            //
            // 这一层保护的场景：产物是**一个文件**（Pixiv 打包开关
            // `settings[pixivMultiPageZipSettingIndex]`：zip / 单图，`directory` 列里存的是文件名）。
            // 文件不是目录，`Directory(文件).existsSync()` 恒为 false，
            // 于是会掉进这里；若照旧直接改 DB，记录就被指到一个**不存在的路径**上 ——
            // 而文件产物不会被目录扫描补录回来，等于那个包**永久从库里消失**
            // （内容还在磁盘上，但应用里再也看不到，比报错更难发现）。
            //
            // 目标目录存在 = "用户手动改过名"，那才是这个工具本来的用途，
            // 行为与以前完全一致。
            if (!newPath.existsSync()) {
              skipped++;
              continue;
            }
            try {
              db.execute(
                'update download set directory = ? where id = ?',
                [expectedDir, id],
              );
              fixed++;
            } catch (_) {
              failed++;
            }
            continue;
          }
          if (newPath.existsSync()) {
            // 目标已存在，跳过避免覆盖
            skipped++;
            continue;
          }
          try {
            await oldPath.rename(newPath.path);
            db.execute(
              'update download set directory = ? where id = ?',
              [expectedDir, id],
            );
            fixed++;
          } catch (e, s) {
            failed++;
            LogManager.addLog(
              LogLevel.warning,
              'OnlineDownload',
              'fixDirectoryNames failed for $id: $e\n$s',
            );
          }
        }
      } catch (e, s) {
        LogManager.addLog(
          LogLevel.warning,
          'OnlineDownload',
          'fixDirectoryNames DB error: $e\n$s',
        );
      } finally {
        db?.dispose();
      }
    }
    App.notifyLocalDataChanged();
    return (fixed: fixed, failed: failed, skipped: skipped);
  }

  /// 从 `download.db` 的 `json` 列解析**来源标识**（只认 `sourceKey`）。
  ///
  /// 解析失败 / 字段缺失一律返回空串。调用方据此**跳过**该行，
  /// **不得**退回"按 id 前缀猜来源" —— 猜错的后果是对别的源做写盘改名，
  /// 而 `fixDirectoryNames` 会真的重命名磁盘目录。
  ///
  /// 与本地库分派同口径（`local_library_static.dart` 的 `_downloadSourceKeyFor`），
  /// 避免两边对"这条记录属于哪个源"给出不同答案。
  static String _sourceKeyOfDownloadRow(String? jsonText) {
    final raw = jsonText?.trim() ?? '';
    if (raw.isEmpty) {
      return '';
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded['sourceKey']?.toString().trim() ?? '';
      }
    } catch (_) {
      // 坏 JSON 当作"没有来源信息"处理：跳过比误判安全。
    }
    return '';
  }
}

class _ChapterRecord {
  _ChapterRecord(this.root, this.directory, this.id, this.completed,
      this.pageCounts, this.pageBytes, this.sizeBytes);
  final String root;
  final String directory;
  final String id;
  final Set<int> completed;
  final Map<int, int> pageCounts;
  final Map<int, int> pageBytes;
  final int sizeBytes;
}

class _Semaphore {
  _Semaphore(this._maxCount);

  final int _maxCount;
  int _current = 0;
  final _queue = <Completer<void>>[];

  Future<void> run(Future<void> Function() fn) async {
    if (_current >= _maxCount) {
      final completer = Completer<void>();
      _queue.add(completer);
      await completer.future;
    }
    _current++;
    try {
      await fn();
    } finally {
      _current--;
      if (_queue.isNotEmpty) {
        _queue.removeAt(0).complete();
      }
    }
  }
}

String bytesPerSecToText(int bytesPerSec) {
  if (bytesPerSec < 1024) return '$bytesPerSec B/s';
  if (bytesPerSec < 1024 * 1024) {
    return '${(bytesPerSec / 1024).toStringAsFixed(2)} KB/s';
  }
  if (bytesPerSec < 1024 * 1024 * 1024) {
    return '${(bytesPerSec / 1024 / 1024).toStringAsFixed(2)} MB/s';
  }
  return '${(bytesPerSec / 1024 / 1024 / 1024).toStringAsFixed(2)} GB/s';
}

class _OnlineDownloadCancelled {
  const _OnlineDownloadCancelled();
}

/// EH 图片直链不可用：命中 509 限流页 / 失效 CDN 节点 / 非 2xx 响应 / 解析出空直链。
///
/// 重试同一 URL 无意义（该 URL 本身已失效），必须回到网络层用 nl 换 CDN 节点
/// 重取直链，故 [OnlineDownloadManager._downloadFile] 的通用重试要放行此异常，
/// 由 `_runEhentaiTask` 的 nl 重试循环接手。
class _EhImageLimitReachedException implements Exception {
  const _EhImageLimitReachedException(this.url, this.reason);

  final String url;

  /// 判定依据（如 `HTTP 509`、`content-type text/html`、`empty url`），进日志用。
  final String reason;

  @override
  String toString() => 'EH image unavailable ($reason): $url';
}

class OnlineDownloadedComic extends DownloadedComic {
  OnlineDownloadedComic({
    required this.rootPath,
    required this.directoryName,
    required super.comicId,
    required super.title,
    required super.author,
    super.description,
    super.thumbUrl,
    required super.chapters,
    required super.downloadedChapters,
    super.size,
    super.tagList,
    super.sourceTime,
  });

  factory OnlineDownloadedComic.fromDownloadedComic(
    DownloadedComic comic, {
    required String rootPath,
    required String directoryName,
  }) {
    return OnlineDownloadedComic(
      rootPath: rootPath,
      directoryName: directoryName,
      comicId: comic.comicId,
      title: comic.title,
      author: comic.author,
      description: comic.description,
      thumbUrl: comic.thumbUrl,
      chapters: comic.chapters,
      downloadedChapters: comic.downloadedChapters,
      size: comic.size,
      tagList: comic.tagList,
      sourceTime: comic.sourceTime,
    )
      ..time = comic.time
      ..directory = directoryName;
  }

  final String rootPath;
  final String directoryName;

  String get rootDirectoryPath =>
      '$rootPath${Platform.pathSeparator}$directoryName';

  @override
  String? get fileSystemPath => rootDirectoryPath;

  @override
  String? get localCoverPath {
    for (final name in const ['cover.jpg', 'cover.webp', 'cover.png']) {
      final path = '$rootDirectoryPath${Platform.pathSeparator}$name';
      if (File(path).existsSync()) {
        return path;
      }
    }
    return null;
  }

  @override
  bool get canDelete => false;

  @override
  Widget createReadingPage({int? ep, int? page}) {
    final epsMap = <String, String>{};
    for (var i = 0; i < chapters.length; i++) {
      epsMap[(i + 1).toString()] = chapters[i];
    }
    return ComicReadingPage(
      OnlineLocalReadingData(
        title: title,
        id: id,
        rootDirectoryPath: rootDirectoryPath,
        chapters: epsMap,
      ),
      page ?? 1,
      ep ?? 1,
    );
  }
}

/// jm 在线下载漫画的本地包装：提供磁盘路径、封面、阅读页。
/// 与 OnlineDownloadedComic 平行（picacg 专用），区别在 id 带 jm 前缀、来源为禁漫。
class OnlineDownloadedJmComic extends DownloadedJmComic {
  OnlineDownloadedJmComic({
    required this.rootPath,
    required this.directoryName,
    required super.comicId,
    required super.name,
    super.author,
    super.size,
    required super.downloadedChapters,
    super.epNames,
    super.tagList,
  });

  factory OnlineDownloadedJmComic.fromDownloadedJmComic(
    DownloadedJmComic comic, {
    required String rootPath,
    required String directoryName,
  }) {
    return OnlineDownloadedJmComic(
      rootPath: rootPath,
      directoryName: directoryName,
      comicId: comic.comicId,
      name: comic.name,
      author: comic.author,
      size: comic.size,
      downloadedChapters: comic.downloadedChapters,
      epNames: comic.epNames,
      tagList: comic.tagList,
    )
      ..time = comic.time
      ..directory = directoryName;
  }

  final String rootPath;
  final String directoryName;

  String get rootDirectoryPath =>
      '$rootPath${Platform.pathSeparator}$directoryName';

  @override
  String? get fileSystemPath => rootDirectoryPath;

  @override
  String? get localCoverPath {
    for (final name in const ['cover.jpg', 'cover.webp', 'cover.png']) {
      final path = '$rootDirectoryPath${Platform.pathSeparator}$name';
      if (File(path).existsSync()) {
        return path;
      }
    }
    return null;
  }

  @override
  bool get canDelete => false;

  @override
  Widget createReadingPage({int? ep, int? page}) {
    final epsMap = <String, String>{};
    final epList = eps;
    for (var i = 0; i < epList.length; i++) {
      epsMap[(i + 1).toString()] = epList[i];
    }
    return ComicReadingPage(
      OnlineLocalReadingData(
        title: name,
        id: id,
        rootDirectoryPath: rootDirectoryPath,
        chapters: epsMap,
        isJm: true,
        jmComicId: comicId,
      ),
      page ?? 1,
      ep ?? 1,
    );
  }
}

/// ehentai 在线下载画廊的本地包装：提供磁盘路径、封面、阅读页。
/// 与 OnlineDownloadedComic / OnlineDownloadedJmComic 平行；ehentai 为单画廊
/// 多图、无章节，页图平铺在下载目录根（1.{ext}…pageCount.{ext}）。
class OnlineDownloadedGallery extends DownloadedGallery {
  OnlineDownloadedGallery({
    required this.rootPath,
    required this.directoryName,
    required super.galleryTitle,
    super.subtitle,
    super.uploader,
    required super.link,
    super.coverPath,
    super.size,
    super.tagList,
    super.sourceTime,
    super.pageCount,
  });

  factory OnlineDownloadedGallery.fromDownloadedGallery(
    DownloadedGallery gallery, {
    required String rootPath,
    required String directoryName,
  }) {
    return OnlineDownloadedGallery(
      rootPath: rootPath,
      directoryName: directoryName,
      galleryTitle: gallery.galleryTitle,
      subtitle: gallery.subtitle,
      uploader: gallery.uploader,
      link: gallery.link,
      coverPath: gallery.coverPath,
      size: gallery.size,
      tagList: gallery.tagList,
      sourceTime: gallery.sourceTime,
      pageCount: gallery.pageCount,
    )
      ..time = gallery.time
      ..directory = directoryName;
  }

  final String rootPath;
  final String directoryName;

  String get rootDirectoryPath =>
      '$rootPath${Platform.pathSeparator}$directoryName';

  @override
  String? get fileSystemPath => rootDirectoryPath;

  @override
  String? get localCoverPath {
    for (final name in const ['cover.jpg', 'cover.webp', 'cover.png']) {
      final path = '$rootDirectoryPath${Platform.pathSeparator}$name';
      if (File(path).existsSync()) {
        return path;
      }
    }
    return null;
  }

  @override
  bool get canDelete => false;

  @override
  Widget createReadingPage({int? ep, int? page}) {
    // 无章节：chapters 传空 map → hasEp=false → 读根目录平铺图。
    return ComicReadingPage(
      OnlineLocalReadingData(
        title: name,
        id: id,
        rootDirectoryPath: rootDirectoryPath,
        chapters: const <String, String>{},
        isEhentai: true,
        tagFlatTags: tagList,
      ),
      page ?? 1,
      ep ?? 1,
    );
  }
}

/// nhentai 在线下载画廊的本地包装：提供磁盘路径、封面、阅读页。
/// 与 OnlineDownloadedGallery 平行；nhentai 为单画廊多图、无章节，
/// 页图平铺在下载目录根（1.{ext}…pageCount.{ext}）。
class OnlineDownloadedNhentai extends NhentaiDownloadedComic {
  OnlineDownloadedNhentai({
    required this.rootPath,
    required this.directoryName,
    required super.comicID,
    required super.title,
    super.size,
    super.cover,
    super.tagList,
    super.categorizedTags,
  });

  factory OnlineDownloadedNhentai.fromNhentaiDownloadedComic(
    NhentaiDownloadedComic comic, {
    required String rootPath,
    required String directoryName,
  }) {
    return OnlineDownloadedNhentai(
      rootPath: rootPath,
      directoryName: directoryName,
      comicID: comic.comicID,
      title: comic.title,
      size: comic.size,
      cover: comic.cover,
      tagList: comic.tagList,
      categorizedTags: comic.categorizedTags,
    )
      ..time = comic.time
      ..directory = directoryName;
  }

  final String rootPath;
  final String directoryName;

  String get rootDirectoryPath =>
      '$rootPath${Platform.pathSeparator}$directoryName';

  @override
  String? get fileSystemPath => rootDirectoryPath;

  @override
  String? get localCoverPath {
    for (final name in const ['cover.jpg', 'cover.webp', 'cover.png']) {
      final path = '$rootDirectoryPath${Platform.pathSeparator}$name';
      if (File(path).existsSync()) {
        return path;
      }
    }
    return null;
  }

  @override
  bool get canDelete => false;

  @override
  Widget createReadingPage({int? ep, int? page}) {
    // 无章节：chapters 传空 map → hasEp=false → 读根目录平铺图。
    return ComicReadingPage(
      OnlineLocalReadingData(
        title: name,
        id: id,
        rootDirectoryPath: rootDirectoryPath,
        chapters: const <String, String>{},
        isNhentai: true,
        tagFlatTags: tagList,
        tagCategorizedTags: categorizedTags,
      ),
      page ?? 1,
      ep ?? 1,
    );
  }
}

/// 自定义源（Pixiv / Komiic / 后续注册进源表、走在线下载的第三方源）条目的本地
/// 包装：提供磁盘路径、封面、阅读页。
///
/// 与 OnlineDownloadedComic / OnlineDownloadedJmComic / OnlineDownloadedGallery /
/// OnlineDownloadedNhentai **平行**，补的是 [OnlineDownloadManager.loadCompletedDownloads]
/// 里唯一缺失的那一个包装类。
///
/// ## 为什么必须有它
///
/// 自定义源的元数据由 [CustomDownloadedItem] 承载，而它自带的 `createReadingPage`
/// 造的是老体系的 `LocalReadingData` —— 那个类**没有目录路径**，`loadEp` 只能回头
/// 问 `DownloadManager` 的章节长度，而这条下载走的是 `OnlineDownloadManager` +
/// download.db，**根本不在那套体系里** → 退化成 `List.filled(1, "")`
/// （1 页、路径为空）→ 症状是「已下载页里列表显示正常、点进去打不开」。
///
/// ## 为什么用 [LocalPathReadingData] 而不是 [OnlineLocalReadingData]
///
/// [OnlineLocalReadingData] 只认「`rootDirectoryPath` 下按 `1.jpg`… 平铺」这一种
/// 产物形态，两处硬伤：
/// 1. 它的 `loadEpNetwork` 直接列目录，**不剔除 `cover.jpg`**，而 `_imageIndex`
///    把非数字文件名当 0 —— 封面会排到第 1 页、整本后移一页。Pixiv 的目录形态
///    产物恰好把 `cover.jpg` 与页图**平铺在同一个目录**里（见 `_runPixivTask`）。
/// 2. 它**不认文件产物**：Pixiv 的 zip / 单图形态（`settings[pixivMultiPageZipSettingIndex]`）在这里会拿到
///    一个 `Directory(zip 路径)`，不存在 → 空列表 → 又变成打不开。
///
/// [LocalPathReadingData] 走的是 `_buildDownloadedEpisodeFilesForEp` —— 28 号计划
/// 落地的**唯一形态分岔口**（目录 / 压缩包 / 单图三种都认，且与目录形态同口径剔
/// 封面），也正是 managed 模式下 `LocalLibraryComicItem` 走的那条路。用它才能让
/// "仅本应用下载目录"档与其它档**读到同一批页**。
class OnlineDownloadedCustom extends CustomDownloadedItem {
  OnlineDownloadedCustom({
    required this.rootPath,
    required this.directoryName,
    required super.downloadedEps,
    super.chapters,
    required super.id,
    required super.name,
    required super.subTitle,
    required super.tags,
    required super.sourceKey,
    required super.sourceName,
    required super.cover,
    required super.comicId,
    super.comicSize,
    super.width,
    super.height,
    super.pageCount,
    super.authorId,
    super.installationId,
    // 120 号计划 G4 S7：父类 `CustomDownloadedItem.uploader` 必须一并转发，
    // 否则已下载列表回读经本包装后会把 JS 下载记录上传者丢成 ''。
    super.uploader,
  });

  factory OnlineDownloadedCustom.fromCustomDownloadedItem(
    CustomDownloadedItem item, {
    required String rootPath,
    required String directoryName,
  }) {
    return OnlineDownloadedCustom(
      rootPath: rootPath,
      directoryName: directoryName,
      downloadedEps: item.downloadedEps,
      chapters: item.chapters,
      id: item.id,
      name: item.name,
      subTitle: item.subTitle,
      tags: item.tags,
      sourceKey: item.sourceKey,
      sourceName: item.sourceName,
      cover: item.cover,
      comicId: item.comicId,
      comicSize: item.comicSize,
      width: item.width,
      height: item.height,
      pageCount: item.pageCount,
      authorId: item.authorId,
      installationId: item.installationId,
      uploader: item.uploader,
    )
      ..time = item.time
      ..directory = directoryName;
  }

  final String rootPath;
  final String directoryName;

  /// 作品在磁盘上的绝对路径。
  ///
  /// ⚠️ **不保证是目录**：28 号之后 Pixiv 的产物可能是一个 zip 或一个图片文件，
  /// 此时 `directoryName` 带扩展名、这里指向那个文件。所有消费侧都必须按
  /// "路径"而不是"目录"来对待它（`_buildDownloadedEpisodeFilesForEp` 已同口径）。
  String get rootDirectoryPath =>
      '$rootPath${Platform.pathSeparator}$directoryName';

  @override
  String? get fileSystemPath => rootDirectoryPath;

  /// 本地封面：与其它 Online* 类**同口径**（作品目录下的 `cover.*`）。
  ///
  /// 为什么不直接沿用 [CustomDownloadedItem.localCoverPath]：那个读的是 `cover`
  /// 字段，而自定义源的该字段存的是**网络 URL**（Pixiv 的 `i.pximg.net` 链接），
  /// `File(url).existsSync()` 恒为 false → 新包装类会让列表封面变空。所以先按本地
  /// 路径找，找不到才回退父类（父类能处理"cover 字段本身就是本地路径"的老记录）。
  @override
  String? get localCoverPath {
    for (final name in const ['cover.jpg', 'cover.webp', 'cover.png']) {
      final path = '$rootDirectoryPath${Platform.pathSeparator}$name';
      if (File(path).existsSync()) {
        return path;
      }
    }
    return super.localCoverPath;
  }

  /// 与其它 Online* 类一致：这些条目由 `OnlineDownloadManager` 管理，
  /// **删除必须走它自己的链路**，条目级的"删除下载"在旧的 DownloadManager 里
  /// 找不到对应目录（下载根本不在那儿），放开会得到"删不掉"或删错东西。
  @override
  bool get canDelete => false;

  @override
  Widget createReadingPage({int? ep, int? page}) {
    // eps / hasEp 的算法与 [CustomDownloadedItem.createReadingPage] **逐字一致**：
    // 只换 ReadingData 的实现并补上目录路径，其余（章节名、收藏类型、ep 语义）
    // 一个字都不改 —— 换包装类不该顺带改变阅读器里看得见的东西。
    final epsMap = <String, String>{};
    if (chapters != null) {
      epsMap.addAll(chapters!);
    } else {
      epsMap['1'] = 'EP 1';
    }
    final data = LocalPathReadingData(
      title: name,
      id: id,
      downloadId: id,
      sourceKey: sourceKey,
      directoryPath: rootDirectoryPath,
      hasEp: epsMap.isNotEmpty,
      eps: epsMap,
      comicType: comicTypeForDownloadType(type),
      favoriteType: customDownloadedFavoriteType(sourceKey),
      tagFlatTags: tags,
      // 空 episodeFiles = 让 `loadEp` 每次都按 `directoryPath` 现场列页
      // （目录 / 压缩包 / 单图三形态的唯一分岔口在那里）。
      episodeFiles: const <int, List<String>>{},
      downloadedEpisodeIndexes: downloadedEps,
      // 自定义源没有"本地图集按时间/名称排序"这套设置，关掉以免读设置项。
      supportsImageSort: false,
    );
    return ComicReadingPage(data, page ?? 1, ep ?? 1);
  }
}

class OnlineLocalReadingData extends ReadingData {
  OnlineLocalReadingData({
    required this.title,
    required this.id,
    required this.rootDirectoryPath,
    required this.chapters,
    this.isJm = false,
    this.jmComicId,
    this.isEhentai = false,
    this.isNhentai = false,
    this.tagFlatTags = const <String>[],
    this.tagCategorizedTags = const <String, List<String>>{},
    @visibleForTesting Dio? imageDio,
    @visibleForTesting
    Future<({String chapterId, List<String> urls})> Function(int)?
        jmChapterLoader,
    @visibleForTesting LocalJmPageRecombiner? jmRecombiner,
  })  : _imageDio = imageDio,
        _jmChapterLoader = jmChapterLoader,
        _jmRecombiner = jmRecombiner;

  final LocalJmPageRecombiner? _jmRecombiner;
  final Dio? _imageDio;
  final Future<({String chapterId, List<String> urls})> Function(int)?
      _jmChapterLoader;

  @override
  final String title;

  @override
  final String id;

  final String rootDirectoryPath;

  final Map<String, String> chapters;

  /// 是否为禁漫源；为 true 时缺图/坏图可走网络回退重下（含图块重组）。
  final bool isJm;

  /// 禁漫数字 id（不含 jm 前缀），用于回退时拉取在线章节图片列表。
  final String? jmComicId;

  /// 是否为 ehentai 源（单画廊多图、无章节）。为 true 时 sourceKey/comicType/
  /// favoriteType 走 ehentai，hasEp=false 读根目录平铺图。
  final bool isEhentai;

  /// 是否为 nhentai 源（单画廊多图、无章节）。与 ehentai 同构：hasEp=false 读
  /// 根目录平铺图，sourceKey/comicType/favoriteType 走 nhentai。
  final bool isNhentai;

  final List<String> tagFlatTags;
  final Map<String, List<String>> tagCategorizedTags;

  /// 缓存每个 ep 的在线章节信息，避免重复网络请求。
  /// key = ep 序号(1-based)，value = (chapterId, urls)。
  final Map<int, ({String chapterId, List<String> urls})> _jmEpCache = {};

  // Reader-session metadata only. Retain repaired paths across retry-policy
  // changes and shared-queue history eviction, never raw or decoded bytes.
  final _jmRepairedFiles = <String, File>{};

  @override
  String get downloadId => id;

  @override
  String get sourceKey => isJm
      ? 'jm'
      : isEhentai
          ? 'ehentai'
          : isNhentai
              ? 'nhentai'
              : 'picacg';

  @override
  Iterable<String> get untranslatedTagFlatTags => tagFlatTags;

  @override
  Map<String, List<String>> get untranslatedTagCategorizedTags =>
      tagCategorizedTags;

  @override
  ComicType get comicType => isJm
      ? ComicType.jm
      : isEhentai
          ? ComicType.ehentai
          : isNhentai
              ? ComicType.nhentai
              : ComicType.picacg;

  @override
  bool get hasEp => chapters.isNotEmpty;

  @override
  Map<String, String>? get eps => hasEp ? chapters : null;

  @override
  bool get downloaded => false;

  @override
  FavoriteType get favoriteType => isJm
      ? FavoriteType.jm
      : isEhentai
          ? FavoriteType.ehentai
          : isNhentai
              ? FavoriteType.nhentai
              : FavoriteType.picacg;

  @override
  Future<List<String>> loadEpNetwork(int ep) async {
    final dir = Directory(
      hasEp
          ? '$rootDirectoryPath${Platform.pathSeparator}$ep'
          : rootDirectoryPath,
    );
    if (!await dir.exists()) {
      // 41 号：**这里原本是"静默返回空"** —— 直接 `return const []`。
      //
      // 后果是"这条记录指向的目录不存在"在界面上只表现为「未知错误」
      // （`comic_reading_page.dart:499` 显示的是 `errorMessage ?? "未知错误"`，
      // 而这里既不抛异常、也不留日志），排查时完全没有线索 ——
      // 41 号查这个真机故障为此耗了很多轮。
      //
      // 现在记一条 warning。**注意返回值不变**（仍然返回空列表）：
      // 目录真的不在是合法状态（内容被删、记录残留），不该因此抛错让阅读器崩，
      // 只是必须留下可查的痕迹。
      LogManager.addLog(
        LogLevel.warning,
        'OnlineDownload',
        '本地阅读：目录不存在，将返回空页列表。\n'
            '  id=$id  ep=$ep  hasEp=$hasEp\n'
            '  rootDirectoryPath=$rootDirectoryPath\n'
            '  期望目录=$dir\n'
            '提示：这条记录可能来自一个**已被搬空的旧下载根**'
            '（同一个 id 在多个下载根的 download.db 里各有一份时，'
            '去重会优先保留实体真实存在的那条）。',
      );
      return const <String>[];
    }
    final files = dir
        .listSync()
        .whereType<File>()
        .where(_isImageFile)
        .toList(growable: false)
      ..sort((a, b) => _imageIndex(a).compareTo(_imageIndex(b)));
    if (!isJm) return files.map((file) => file.path).toList(growable: false);
    // A successful repair can change extension. Keep every user file on disk,
    // but do not show its old empty placeholder beside the completed same page.
    final nonemptyPages = <int>{};
    final nonemptyPaths = <String>{};
    for (final file in files) {
      try {
        if (await _hasLocalBytes(file)) {
          nonemptyPaths.add(file.path);
          if (_imageIndex(file) > 0) nonemptyPages.add(_imageIndex(file));
        }
      } on FileSystemException {
        // Unknown readability is not proof of emptiness; preserve this entry.
        nonemptyPaths.add(file.path);
      }
    }
    return [
      for (final file in files)
        if (nonemptyPaths.contains(file.path) ||
            !nonemptyPages.contains(_imageIndex(file)))
          file.path,
    ];
  }

  bool get _canRepairJm => isJm && jmComicId?.isNotEmpty == true;

  static Future<bool> _hasLocalBytes(File file) async =>
      await file.exists() && await file.length() > 0;

  @override
  Future<ReaderPageSource> resolvePageSource(
      int ep, int page, String url) async {
    final local = await super.resolvePageSource(ep, page, url);
    if (!_canRepairJm ||
        url.isEmpty ||
        url.startsWith('http://') ||
        url.startsWith('https://') ||
        (local.byteLength ?? 0) > 0) {
      // This also preserves the inherited privileged-file reading path.
      return local;
    }
    try {
      if (await _hasLocalBytes(File(url))) return local;
    } on FileSystemException {
      // A permissions/IO error must never be reclassified as a missing page.
      return local;
    }
    final identity = local.identity;
    // Do not open the inherited missing-file source: that path cannot repair.
    await local.dispose();
    return LocalJmRepairReaderSource(
        identity: identity, open: (abort) => _repairTicket(url, abort));
  }

  @override
  Future<StreamImageLoadResult> loadOriginalNetworkWithProgress(
      int ep, int page, String url,
      {StreamImageAbortSignal? abortSignal}) async {
    final abort = StreamImageAbortSignal();
    if (abortSignal?.isAborted == true) abort.abort();
    if (abortSignal != null) {
      unawaited(abortSignal.aborted.then((_) => abort.abort()));
    }
    void check() {
      if (abort.isAborted) throw StateError('Local image load cancelled');
    }

    check();
    var file = File(url);
    LocalJmPageRepairTicket? ticket;
    if (!await _hasLocalBytes(file)) {
      check();
      if (!_canRepairJm) throw Exception('图片缺失且无法重新下载: $url');
      ticket = _repairTicket(url, abort);
      try {
        file = await ticket.file;
      } catch (_) {
        // The progress entry has no source.dispose hook. Its failed load must
        // retain ownership until non-preemptible metadata/recombine work ends.
        await ticket.settled;
        rethrow;
      }
    }
    check();
    final length = await file.length();
    check();
    Stream<List<int>> read() async* {
      check();
      final release = ReaderPageFileLease.acquire(file);
      try {
        await for (final chunk in file.openRead()) {
          check();
          yield chunk;
        }
        check();
      } finally {
        release();
      }
    }

    return StreamImageLoadResult(
        stream: read(),
        expectedTotalBytes: length,
        cancel: () async {
          abort.abort();
          ticket?.cancel();
          await ticket?.settled;
        });
  }

  @override
  Stream<List<int>> loadImageNetwork(int ep, int page, String url) async* {
    final result = await loadOriginalNetworkWithProgress(ep, page, url);
    yield* result.stream;
  }

  String _repairKey(String localPath) {
    var path = p.normalize(p.absolute(localPath));
    final pageNo = _imageIndex(File(path));
    path = p.join(p.dirname(path), '$pageNo');
    if (Platform.isWindows) path = path.toLowerCase();
    return jsonEncode([path, isManagedImageRetry]);
  }

  LocalJmPageRepairTicket _repairTicket(
      String localPath, StreamImageAbortSignal abort) {
    final key = _repairKey(localPath);
    final ticket = LocalJmPageRepairQueue.shared.request(
        key: key,
        abortSignal: abort,
        run: (sharedAbort, token) => _refetchJmPage(localPath,
            key: key, abort: sharedAbort, cancelToken: token));
    return LocalJmPageRepairTicket(ticket.file.then((file) {
      _jmRepairedFiles[p.normalize(p.absolute(localPath))] = file;
      return file;
    }), ticket.settled, ticket.cancel);
  }

  /// Repair only a missing/empty page. The returned file remains user-owned.
  Future<File> _refetchJmPage(String localPath,
      {required String key,
      required StreamImageAbortSignal abort,
      required CancelToken cancelToken}) async {
    void check() {
      if (abort.isAborted || cancelToken.isCancelled) {
        throw StateError('Local image repair cancelled');
      }
    }

    check();
    final f = File(p.normalize(p.absolute(localPath)));
    if (!p.isWithin(p.normalize(p.absolute(rootDirectoryPath)), f.path)) {
      throw StateError('Local repair path is outside the downloaded comic');
    }
    if (await _hasLocalBytes(f)) return f;
    final known = _jmRepairedFiles[f.path] ??
        LocalJmPageRepairQueue.shared.completedFile(key);
    if (known != null && await _hasLocalBytes(known)) return known;
    check();
    final sep = Platform.pathSeparator;
    // 文件名形如 "{pageIndex+1}.{ext}"；上级目录名为 ep 序号（hasEp 时）。
    final fileName = f.uri.pathSegments.isNotEmpty
        ? f.uri.pathSegments.last
        : localPath.split(sep).last;
    final stem = fileName.replaceFirst(RegExp(r'\.[^.]+$'), '');
    final pageNo = int.tryParse(stem);
    if (pageNo == null || pageNo < 1) {
      throw Exception('无法解析页序号: $localPath');
    }
    // ep 序号：父目录名（数字）；无 ep 结构时回退为 1。
    final parentPath = f.parent.path;
    final parentName = parentPath
            .split(RegExp(r'[\\/]'))
            .where((s) => s.isNotEmpty)
            .lastOrNull ??
        '';
    final epNo = hasEp ? (int.tryParse(parentName) ?? 1) : 1;

    final info = await _ensureJmEp(epNo, checkCancelled: check);
    check();
    final urls = info.urls;
    final idx = pageNo - 1;
    if (idx < 0 || idx >= urls.length) {
      throw Exception('页序号超出范围: $pageNo / ${urls.length}');
    }
    final onlineUrl = urls[idx];
    final onlineFileName = Uri.parse(onlineUrl).pathSegments.last;
    final pictureName = onlineFileName.replaceFirst(RegExp(r'\.[^.]+$'), '');
    final originalExt = _onlineExt(onlineUrl);

    final raw = await _downloadJmRawWithRetry(onlineUrl,
        abort: abort, cancelToken: cancelToken, checkCancelled: check);
    check();
    // 056：本地缺页补图与在线阅读一致，按**当前设置**实时生效。
    final ceiling = readJmRecombineMemoryLimit(appdata.settings).bytes;
    final result = _jmRecombiner == null
        ? await JmRecombine.recombine(raw,
            epsId: info.chapterId,
            scrambleId: kJmScrambleId,
            pictureName: pictureName,
            originalExtension: originalExt,
            abortSignal: abort,
            maximumWorkingBytes: ceiling)
        : await _jmRecombiner(raw,
            epsId: info.chapterId,
            scrambleId: kJmScrambleId,
            pictureName: pictureName,
            originalExtension: originalExt,
            maximumWorkingBytes: ceiling);
    // Cancel queued restoration immediately. Running native/worker cleanup
    // retains its JM reservation, and this check also prevents late publication.
    check();
    final type = readerPageTypeFromHeader(result.bytes);
    final extension =
        type.extension == '.bin' ? result.extension : type.extension;
    if (!RegExp(r'^\.[a-zA-Z0-9]+$').hasMatch(extension)) {
      throw StateError('Invalid repaired image extension');
    }
    final basePath = '${f.parent.path}$sep$pageNo';
    final out = File('$basePath$extension');
    if (await _hasLocalBytes(out)) return out;
    check();
    // Use an owned UUID staging name, never a shared canonical .part. This
    // cannot trample a task download or another reader's in-progress writer.
    final staged = File(
        p.join(f.parent.path, '.reader-repair-${const Uuid().v4()}.pending'));
    try {
      await writeDownloadStreamFile(
          target: staged,
          stream: Stream.value(result.bytes),
          checkCancelled: check,
          expectedLength: result.bytes.length);
      check();
      // No await between this final nonempty guard and the short commit, so
      // another repair in this isolate cannot replace an existing user page.
      if (f.existsSync() && f.lengthSync() > 0) return f;
      if (out.existsSync() && out.lengthSync() > 0) return out;
      staged.renameSync(out.path);
      return out;
    } finally {
      // Only this invocation's staging file is owned; adjacent extensions and
      // the original zero-byte placeholder remain untouched.
      if (await staged.exists()) await staged.delete();
    }
  }

  /// 拉取并缓存某 ep 的在线章节信息（chapterId + 图片 url 列表）。
  Future<({String chapterId, List<String> urls})> _ensureJmEp(int epNo,
      {required void Function() checkCancelled}) async {
    checkCancelled();
    final cached = _jmEpCache[epNo];
    if (cached != null) return cached;
    if (_jmChapterLoader != null) {
      final entry = await _jmChapterLoader(epNo);
      checkCancelled();
      _jmEpCache[epNo] = entry;
      return entry;
    }
    final infoRes = await JmNetwork().getComicInfo(jmComicId!);
    checkCancelled();
    if (infoRes.error) {
      throw Exception('获取漫画信息失败: ${infoRes.errorMessageWithoutNull}');
    }
    final series = infoRes.data.series;
    String chapterId;
    if (series.isEmpty) {
      // 单章漫画：chapterId 即漫画 id。
      chapterId = jmComicId!;
    } else {
      final sorted = series.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      final i = epNo - 1;
      if (i < 0 || i >= sorted.length) {
        throw Exception('章节序号超出范围: $epNo / ${sorted.length}');
      }
      chapterId = sorted[i].value;
    }
    final chapRes = await JmNetwork().getChapter(chapterId);
    checkCancelled();
    if (chapRes.error) {
      throw Exception('获取章节失败: ${chapRes.errorMessageWithoutNull}');
    }
    final entry = (chapterId: chapterId, urls: chapRes.data);
    _jmEpCache[epNo] = entry;
    return entry;
  }

  Future<Uint8List> _downloadJmRawWithRetry(String url,
      {required StreamImageAbortSignal abort,
      required CancelToken cancelToken,
      required void Function() checkCancelled}) async {
    final managed = isManagedImageRetry;
    var attempt = 0;
    while (true) {
      checkCancelled();
      attempt++;
      // Body validation rejects/cancels its own attempt token. Do not mistake
      // that for consumer cancellation and silently disable standalone retry.
      final attemptToken = CancelToken();
      unawaited(
          cancelToken.whenCancel.then((error) => attemptToken.cancel(error)));
      try {
        final dio = _imageDio ?? logDio();
        try {
          return await fetchHttpImageBytes(dio, url,
              headers: getJmImgHeaders(),
              maximumBytes: 64 << 20,
              cancelToken: attemptToken,
              checkCancelled: checkCancelled);
        } finally {
          if (_imageDio == null) dio.close();
        }
      } catch (error) {
        checkCancelled();
        if (managed || attempt >= 3) rethrow;
        await Future.any<void>([
          Future<void>.delayed(const Duration(seconds: 2)),
          abort.aborted,
        ]);
        checkCancelled();
      }
    }
  }

  static String _onlineExt(String url) {
    final name = Uri.parse(url).pathSegments.last.toLowerCase();
    final dot = name.lastIndexOf('.');
    if (dot < 0) return '.jpg';
    return name.substring(dot);
  }

  @override
  String buildImageKey(int ep, int page, String url) => url;

  static bool _isImageFile(File file) {
    final name = file.path.toLowerCase();
    return name.endsWith('.jpg') ||
        name.endsWith('.jpeg') ||
        name.endsWith('.png') ||
        name.endsWith('.webp') ||
        name.endsWith('.gif');
  }

  static int _imageIndex(File file) {
    final name =
        file.uri.pathSegments.isEmpty ? file.path : file.uri.pathSegments.last;
    final stem = name.replaceFirst(RegExp(r'\.[^.]+$'), '');
    return int.tryParse(stem) ?? 0;
  }
}
