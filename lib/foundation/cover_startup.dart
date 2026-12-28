import 'ai/ai_cover_owners.dart';
import 'cover_cache.dart';
import 'cover_lifecycle_store.dart';
import 'cover_owner_bindings.dart';
import 'cover_local_owners.dart';
import 'cover_explore_owners.dart';
import 'cover_network_favorite_owners.dart';
import 'history.dart';
import 'local_favorites.dart';
import 'local_library.dart';
import 'online_download_manager.dart';
import 'log.dart';
import 'local_cover_cache.dart';
import 'remote_library_data_source.dart';

/// 先安装旧清理入口的保护，再启动业务恢复；此阶段尚不删除图片。
Future<void> initializeCoverLifecycle() async {
  LocalCoverCache.installLegacyProtection();
  final store = await CoverLifecycleStore.forCurrentRoot();
  await store.beginOwnerRecoveryInventory(const [
    CoverOwnerKind.history,
    CoverOwnerKind.localFavorite,
    CoverOwnerKind.aiConversation,
    CoverOwnerKind.aiDownloadQueue,
    CoverOwnerKind.downloadQueue,
    CoverOwnerKind.downloadedWork,
    CoverOwnerKind.localWork,
    CoverOwnerKind.comicExplore,
    CoverOwnerKind.illustrationExplore,
    CoverOwnerKind.networkFavorite,
  ]);
  await CoverCache.instance.initialize();
  _coverRecoveryStarted = true;
}

Future<void>? _coverRecoveryRetry;
bool _coverRecoveryStarted = false;
bool _coverRecoveryAgain = false;

/// 首帧及显式重试共用一次恢复；失败保留屏障，下次触发可重新扫描。
Future<void> restoreCoverLifecycle() {
  _coverRecoveryStarted = true;
  final active = _coverRecoveryRetry;
  if (active != null) return active;
  late final Future<void> task;
  task = _restoreCoverLifecycle().whenComplete(() {
    if (identical(_coverRecoveryRetry, task)) _coverRecoveryRetry = null;
  });
  return _coverRecoveryRetry = task;
}

/// 任何库、目录或存档失败都会保持屏障关闭，而非解释为空。
Future<void> _restoreCoverLifecycle() async {
  final store = await CoverLifecycleStore.forCurrentRoot();
  try {
    await LocalLibraryManager().synchronizeCoverOwners();
    // 收藏两库是**属主恢复的输入**，但启动/重试路径会被设置变更、权限恢复反复
    // 触发：无条件 `init()` 会每次都重开句柄并让 `storageGeneration` 自增，等于
    // 把刚发布的封面属主账本再推翻一次。`ensureReady()` 共享 in-flight、已 ready
    // 时只等一次上下文租约，不会重开两库。
    await Future.wait([
      HistoryManager().init(),
      LocalFavoritesManager().ensureReady(),
    ]);
    await flushCoverOwnerPublications();
    await Future.wait([
      restoreAiConversationCoverOwners(),
      syncAiDownloadQueueCoverOwners(),
      OnlineDownloadManager.instance.loadQueue(),
      synchronizeExploreCoverOwners(enumerate: true),
      synchronizeNetworkFavoriteCoverOwners(enumerate: true),
      RemoteLibraryClient.synchronizeRemoteFavoriteCoverOwnersOnStartup(),
    ]);
    await flushLocalCoverOwnerPublications();
    for (final kind in const [
      CoverOwnerKind.history,
      CoverOwnerKind.localFavorite,
      CoverOwnerKind.aiConversation,
      CoverOwnerKind.aiDownloadQueue
    ]) {
      await store.markOwnerKindEnumerated(kind, complete: true);
    }
    await CoverCache.instance.refreshProtection();
    await CoverCache.instance.collectPreviousSession();
  } catch (error) {
    LogManager.addLog(LogLevel.warning, 'CoverCache',
        '启动关联恢复未完成，保留已有缓存：${error.runtimeType}');
  }
}

/// 设置变更、权限恢复或手动重扫完成后重试一次完整属主恢复。
/// 与启动恢复共用串行任务，避免列表滚动或多次设置回调反复扫描。
Future<void> retryCoverLifecycleAfterSourceRecovery() async {
  if (!_coverRecoveryStarted) return;
  final active = _coverRecoveryRetry;
  if (active != null) {
    _coverRecoveryAgain = true;
    await active;
    if (!_coverRecoveryAgain) return;
    _coverRecoveryAgain = false;
  }
  await restoreCoverLifecycle();
}
