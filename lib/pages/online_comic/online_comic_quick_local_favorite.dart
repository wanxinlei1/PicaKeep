// 在线详情页「长按收藏 → 收藏到本地第一个收藏夹」的共享实现。
//
// 旧版 Pica 的长按收藏 = 一键加到本地收藏的**第一个**夹；详情页改版后这个快捷
// 入口丢了（长按被单独分配给了「取消网络收藏」）。78 号计划把它作为长按轮盘的
// 一项还原，六个在线源共用本文件，避免每个源各写一遍「查夹 → 写库」。
//
// 两条硬口径（都有实测定论，见 `docs/计划/round-01/78-计划-收藏长按轮盘.md` §4/§12）：
// 1. 「第一个夹」必须取组库快照的**组内顺序**（`foldersOf(...).first`）。
//    **不能**用 `LocalFavoritesManager().folderNames` / `visibleFolderNames`：
//    它们读 legacy `folder_order.order_value`，而组内排序 `reorderFolders` 只写
//    组库 `bindings.folder_order`，从不同步 legacy；新夹没有该行会落 0 ⇒ 退化成
//    按夹名排序，用户在收藏页排好的顺序会整个丢失。
// 2. 默认分组里没有夹时**不建夹**（2026-12-06 用户裁决：「有收藏夹的话就添加到
//    第一个，没有的话就提示没有」）。空组返回 [QuickLocalFavoriteOutcome.noFolder]，
//    由调用方提示用户先去收藏页新建 —— 这不是写库失败，语气必须能区分。
library;

import 'package:picakeep/foundation/local_favorite_group_models.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/log.dart';

/// [quickAddToFirstLocalFolder] 的结果。
///
/// 刻意不用裸 [LocalFavoriteAddStatus]：「默认分组里一个收藏夹都没有」既不是
/// 成功也不是写库失败，**不建夹、不写库**，提示必须与 `failed` 分开（否则用户
/// 会以为写入出了 bug）。四种情况与调用方的四条提示一一对应。
enum QuickLocalFavoriteOutcome {
  /// 已加入默认分组的第一个收藏夹。
  added,

  /// 该条目已在这个收藏夹里，没有重复写入。
  alreadyPresent,

  /// 默认分组里没有收藏夹：什么都没写（调用方提示先去收藏页新建）。
  noFolder,

  /// 真实写库失败（含组服务不可用 / 写库抛异常）。
  failed,
}

/// 把 [item] 加进**默认分组**的**第一个**收藏夹（用户看到的排序第一个）。
///
/// 只认默认分组（`localFavoriteDefaultGroupId`）：详情页没有「当前分组」上下文，
/// 本次不跟随收藏页上次选中的分组（那是独立决定，见计划 P2）。其它分组里的夹
/// 一律不看、不跨组合并。
///
/// 没有夹 → [QuickLocalFavoriteOutcome.noFolder]，**不建夹、不写库**。
///
/// 写库一路 `await` 到持久完成才返回：否则会出现「提示已收藏、重启后条目不见了」
/// （旧实现的注释专门警告过这个坑）。
Future<QuickLocalFavoriteOutcome> quickAddToFirstLocalFolder(
    FavoriteItem item) async {
  final service = LocalFavoriteGroupService.instance;
  try {
    // 详情页可以从搜索/探索直接进入，不经过收藏页，组服务可能还没打开。
    // `ensureReady()` 已就绪时只等一次上下文租约（廉价），未就绪才打开一次；
    // 直接读 `foldersOf` 会把「还没打开」误判成「用户没有夹」。
    await LocalFavoritesManager().ensureReady();
  } catch (error) {
    _logFailure('组服务不可用', error);
    return QuickLocalFavoriteOutcome.failed;
  }

  final folders = service.foldersOf(localFavoriteDefaultGroupId);
  if (folders.isEmpty) return QuickLocalFavoriteOutcome.noFolder;

  final folder = folders.first.folderName;
  try {
    final status = await service.addComicAsync(folder, item);
    return switch (status) {
      LocalFavoriteAddStatus.added => QuickLocalFavoriteOutcome.added,
      LocalFavoriteAddStatus.alreadyPresent =>
        QuickLocalFavoriteOutcome.alreadyPresent,
      LocalFavoriteAddStatus.failed => QuickLocalFavoriteOutcome.failed,
    };
  } catch (error) {
    // 结构性写库会抛（夹刚被删 / 上下文受限 / 存储异常）：按失败提示，不能让
    // 异常漏进长按的异步回调里变成未捕获错误。
    _logFailure('写入「$folder」失败', error);
    return QuickLocalFavoriteOutcome.failed;
  }
}

void _logFailure(String what, Object error) {
  LogManager.addLog(
    LogLevel.warning,
    'QuickLocalFavorite',
    '$what：${error.runtimeType} $error',
  );
}
