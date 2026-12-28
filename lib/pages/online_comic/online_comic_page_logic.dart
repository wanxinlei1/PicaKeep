import 'dart:async';

import 'package:flutter/material.dart';

import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/state_controller.dart';
import 'package:picakeep/foundation/trash.dart';
import 'package:picakeep/network/res.dart';
import 'package:uuid/uuid.dart';

/// 通用在线漫画详情页的状态逻辑层。
///
/// 复用项目现有的 [StateController]（GetX 风格的轻量状态管理）。
/// 页面本体（[BaseOnlineComicPage]）保持 [StatelessWidget]，所有可变状态
/// 都外置到这里，通过 [StateBuilder] 绑定刷新。
///
/// 泛型 [T] 为各源站的详情数据模型（如 `PicacgComicItem` / `JmComicInfo`）。
class OnlineComicPageLogic<T> extends StateController {
  OnlineComicPageLogic({
    required this.loadData,
    this.loadFavoriteState,
    this.loadLikeState,
    this.onDataLoaded,
    this.debugScope = 'OnlineComic',
  });

  /// 详情数据加载入口，由子类页面提供（通常是某个 `XxxNetwork().getComicInfo(id)`）。
  final Future<Res<T>> Function() loadData;

  /// 收藏态加载入口（可选）。数据加载成功后调用，结果写入 [favorite]。
  /// 与原项目 `get()` 保持同一时机，避免收藏图标在数据出现后才闪现。
  final Future<bool> Function(T data)? loadFavoriteState;

  /// 点赞态加载入口（可选）。数据加载成功后调用，结果写入 [liked]。
  final Future<bool> Function(T data)? loadLikeState;

  /// Called once for each successful data load, outside widget build.
  final Future<void> Function(T data, String operationId)? onDataLoaded;

  /// 日志标题（只影响日志定位，不参与 UI 与错误判定）。
  final String debugScope;

  /// 已加载到的详情数据；为 null 表示尚未加载成功。
  T? data;

  /// 错误信息；非 null 表示加载失败，进入错误态。
  ///
  /// 保留请求层给出的原始文案（可能是英文异常），UI 层通过
  /// `describeOnlineSourceError` 统一映射成中文标题/正文，原始值只进诊断详情。
  String? error;

  /// 失败的结构化类型；请求层未给出时为空。
  ResErrorCode? errorCode;

  /// 失败时的 HTTP 状态码；未知时为空。
  int? statusCode;

  /// 是否正在加载（初始为 true，首帧即骨架态）。
  bool loading = true;

  /// 本地/平台收藏态。子类可在 `onFavorite` 完成后通过 [setFavorite] 同步。
  bool favorite = false;

  /// 收藏请求进行中，用于锁住操作并提供即时反馈。
  bool favoriteBusy = false;

  /// 本地收藏（长按轮盘「收藏到本地」）写入进行中。
  ///
  /// 只做**重入保护**（长按连点/轮盘重复选择不重复写库），不驱动 UI ——
  /// 图标 busy 态用的是 [favoriteBusy]，因此直接赋值即可，不需要 [update]。
  /// 放在这里是因为页面本体是 [StatelessWidget]、子类还都是 const 构造，
  /// 本来就放不了可变字段（可变状态统一外置到本类）。
  bool localFavoriteBusy = false;

  /// 点赞态。子类可在 `onLike` 完成后通过 [setLiked] 同步。
  bool liked = false;

  /// 已下载状态。由 [checkDownloadedState] 异步设置。
  bool downloaded = false;

  /// 删除操作进行中（防止弹窗/删除被重复触发）。
  bool isDeleting = false;

  /// 详情页滚动控制器，用于驱动 AppBar 标题随滚动渐显。
  final ScrollController scrollController = ScrollController();

  /// AppBar 标题是否显示（滚动越过封面高度阈值后为 true）。
  bool showAppbarTitle = false;

  /// 滚动渐显阈值（像素），对齐原项目封面高度 136。
  static const double _appbarTitleThreshold = 136;

  /// 防止首次加载被重复触发（builder 可能多次重建）。
  bool _loadStarted = false;

  int _loadGeneration = 0;

  /// 防止滚动监听被重复挂载。
  bool _scrollAttached = false;

  /// 由 builder 在首次构建时调用，安全地触发一次加载。
  ///
  /// 不在 builder 内同步调用 [update]，避免 build 期间 setState 报错——
  /// 这里把加载放进异步任务，加载结束后再 [update]。
  void startLoadingIfNeeded() {
    if (_loadStarted) return;
    _loadStarted = true;
    // 显式丢弃 future：异常已在 [_load] 内被捕获，这里不需要 await 也不会
    // 产生未处理的异步错误。
    unawaited(_load());
  }

  /// 拉取详情数据。
  ///
  /// 无论成功、`Res.error` 还是抛异常，都在 `finally` 里按 generation 检查后
  /// 退出加载态——异常路径漏掉 `loading = false` 会让页面永远停在骨架屏。
  Future<void> _load() async {
    final generation = ++_loadGeneration;
    final operationId = 'online-${const Uuid().v4()}';
    try {
      final res = await loadData();
      if (generation != _loadGeneration) return;
      if (res.error) {
        error = res.errorMessageWithoutNull;
        errorCode = res.errorCode;
        statusCode = res.statusCode;
        // 失败一次记一条（含原始文案/错误码/状态码），不重复刷屏。
        LogManager.addLog(
          LogLevel.warning,
          debugScope,
          'detail load failed: raw=${res.errorMessageWithoutNull} '
          'code=${res.errorCode?.name ?? '-'} '
          'status=${res.statusCode?.toString() ?? '-'}',
        );
      } else {
        data = res.data;
        error = null;
        errorCode = null;
        statusCode = null;
        final dataObserver = onDataLoaded;
        if (dataObserver != null) {
          unawaited(dataObserver(res.data, operationId));
        }
        final loader = loadFavoriteState;
        if (loader != null) {
          try {
            favorite = await loader(res.data);
          } catch (_) {
            // 收藏态加载失败不影响详情展示。
          }
        }
        final likeLoader = loadLikeState;
        if (likeLoader != null) {
          try {
            liked = await likeLoader(res.data);
          } catch (_) {
            // 点赞态加载失败不影响详情展示。
          }
        }
      }
    } catch (e, stackTrace) {
      if (generation != _loadGeneration) return;
      error = e.toString();
      errorCode = null;
      statusCode = null;
      LogManager.addLog(
        LogLevel.error,
        debugScope,
        'detail load threw: $e\n$stackTrace',
      );
    } finally {
      // 旧请求（已被更新的加载替代）不得改回新请求的状态。
      if (generation == _loadGeneration) {
        loading = false;
        update();
      }
    }
  }

  /// 重试：重置为加载态并重新拉取。
  void retry() {
    data = null;
    error = null;
    errorCode = null;
    statusCode = null;
    loading = true;
    update();
    unawaited(_load());
  }

  /// 由子类在收藏操作完成后调用，刷新收藏按钮图标。
  void setFavorite(bool value) {
    if (favorite == value) return;
    favorite = value;
    update();
  }

  void setFavoriteBusy(bool value) {
    if (favoriteBusy == value) return;
    favoriteBusy = value;
    update();
  }

  /// 由子类在点赞操作完成后调用，刷新点赞按钮图标。
  void setLiked(bool value) {
    if (liked == value) return;
    liked = value;
    update();
  }

  /// 检测当前漫画是否已下载（本地库 + 下载数据库双通道）。
  Future<void> checkDownloadedState(List<String> candidates) async {
    if (isDeleting) return;
    try {
      final localItem =
          LocalLibraryManager().findCachedByCandidates(candidates);
      final result = localItem != null ||
          DownloadManager().resolveExistingId(candidates) != null;
      if (downloaded == result) return;
      downloaded = result;
      update();
    } catch (_) {}
  }

  /// 删除本地已下载内容并重置状态。
  /// 优先走 TrashManager（与本地详情页行为一致，支持回收站）。
  Future<void> deleteDownload(List<String> candidates) async {
    try {
      final item = LocalLibraryManager().findCachedByCandidates(candidates);
      if (item != null) {
        await TrashManager.instance.deleteItem(item);
      } else {
        final id = DownloadManager().resolveExistingId(candidates);
        if (id != null) {
          await DownloadManager().delete([id]);
        }
      }
    } catch (_) {}
    LocalLibraryManager().evictCachedCandidates(candidates);
    downloaded = false;
    update();
  }

  /// 直接永久删除（不走回收站）。
  Future<void> deleteDownloadPermanently(List<String> candidates) async {
    try {
      final item = LocalLibraryManager().findCachedByCandidates(candidates);
      if (item != null) {
        await TrashManager.instance.forceDeletePermanently(item);
      } else {
        final id = DownloadManager().resolveExistingId(candidates);
        if (id != null) {
          await DownloadManager().delete([id]);
        }
      }
    } catch (_) {}
    LocalLibraryManager().evictCachedCandidates(candidates);
    downloaded = false;
    update();
  }

  /// 在数据态首次构建时挂载滚动监听（只挂一次）。
  void attachScrollListener() {
    if (_scrollAttached) return;
    _scrollAttached = true;
    scrollController.addListener(_onScroll);
  }

  void _onScroll() {
    if (!scrollController.hasClients) return;
    final next = scrollController.position.pixels > _appbarTitleThreshold;
    if (next != showAppbarTitle) {
      showAppbarTitle = next;
      update();
    }
  }

  @override
  void dispose() {
    scrollController.dispose();
    super.dispose();
  }
}
