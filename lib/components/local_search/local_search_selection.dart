import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_search_data_source.dart';

/// 一条搜索结果的来源种类。
///
/// 三种来源由「本地下载副本」与「本地收藏关系」推导：
/// - [downloaded]：只有本地下载副本（`downloadItem != null`，或非收藏的本地条目）；
/// - [favorite]：只有收藏关系，没有本地下载副本；
/// - [both]：既有本地下载副本又属于本地收藏。
///
/// 收藏结果命中本地库时 `downloadItem` 为空、`localItem` 非空，这一份本地副本
/// 同样算「已下载」——删除/导出可以对它生效；但它仍带着收藏关系，所以不是
/// 「纯已下载」，`添加至本地收藏` 不应把它当作新的下载项。
enum LocalSearchResultKind { downloaded, favorite, both }

/// 取该结果对应的本地已下载副本：下载结果用 `downloadItem`，收藏结果用
/// 收藏命中本地库后挂上的 `localItem`。
DownloadedItem? localSearchDownloadedCopyOf(LocalSearchResult result) =>
    result.downloadItem ?? result.localItem;

LocalSearchResultKind localSearchResultKindOf(LocalSearchResult result) {
  final hasCopy = localSearchDownloadedCopyOf(result) != null;
  final hasFavorite = result.favoriteItem != null;
  if (hasCopy && hasFavorite) return LocalSearchResultKind.both;
  if (hasCopy) return LocalSearchResultKind.downloaded;
  return LocalSearchResultKind.favorite;
}

/// 选中集合的操作视图：按来源分组，供顶栏菜单 / FAB 判定可用性。
///
/// 纯函数、不依赖页面与真实数据源，便于单测覆盖「纯已下载 / 纯收藏 / 混合」。
/// 与计划 §4 第 9 条表对应：
/// - `下载`只对「尚无本地副本的收藏」生效（纯已下载不需要再下载）；
/// - `添加至本地收藏`只对「下载结果」生效（纯收藏本来就在收藏里）；
/// - 混合选择时各操作只取各自的交集子集，不把整批混在一起处理。
class LocalSearchSelectionActions {
  const LocalSearchSelectionActions._({
    required this.selected,
    required this.downloadedCopies,
    required this.downloadsForFavorite,
    required this.downloadableFavorites,
  });

  factory LocalSearchSelectionActions.fromSelection({
    required List<LocalSearchResult> results,
    required List<bool> selected,
  }) {
    final selectedResults = <LocalSearchResult>[];
    final downloadedCopies = <DownloadedItem>[];
    final downloadsForFavorite = <DownloadedItem>[];
    final downloadableFavorites = <LocalSearchResult>[];
    final count =
        selected.length < results.length ? selected.length : results.length;
    for (var i = 0; i < count; i++) {
      if (!selected[i]) continue;
      final result = results[i];
      selectedResults.add(result);
      final copy = localSearchDownloadedCopyOf(result);
      if (copy != null) downloadedCopies.add(copy);
      final download = result.downloadItem;
      if (download != null) downloadsForFavorite.add(download);
      // 已有本地副本的收藏跳过批量下载：再下一次只会得到重复内容。
      if (result.favoriteItem != null && copy == null) {
        downloadableFavorites.add(result);
      }
    }
    return LocalSearchSelectionActions._(
      selected: List<LocalSearchResult>.unmodifiable(selectedResults),
      downloadedCopies: List<DownloadedItem>.unmodifiable(downloadedCopies),
      downloadsForFavorite: List<DownloadedItem>.unmodifiable(
        downloadsForFavorite,
      ),
      downloadableFavorites: List<LocalSearchResult>.unmodifiable(
        downloadableFavorites,
      ),
    );
  }

  /// 选中的结果（按原列表顺序）。
  final List<LocalSearchResult> selected;

  /// 有本地下载副本的条目（删除 / 导出）——含「收藏同时已下载」。
  final List<DownloadedItem> downloadedCopies;

  /// 可添加至本地收藏的下载结果（仅 `downloadItem`，不含收藏挂载的本地副本）。
  final List<DownloadedItem> downloadsForFavorite;

  /// 可批量下载的收藏结果（收藏关系存在且尚无本地副本）。
  final List<LocalSearchResult> downloadableFavorites;

  int get count => selected.length;

  bool get isEmpty => selected.isEmpty;

  bool get canSelectAll => true;

  bool get canExport => selected.isNotEmpty;

  bool get canExportManifest => selected.isNotEmpty;

  bool get canViewDetail => selected.length == 1;

  bool get canBatchDownload => downloadableFavorites.isNotEmpty;

  bool get canAddToLocalFavorites => downloadsForFavorite.isNotEmpty;

  bool get canDelete => downloadedCopies.isNotEmpty;
}
