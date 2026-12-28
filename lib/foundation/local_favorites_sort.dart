import 'package:shared_preferences/shared_preferences.dart';

import 'local_favorites.dart';

/// 本地收藏夹**展开后**列表的展示排序（124 §124.1）。
///
/// 为什么是**全局**一个设置、不按收藏夹记：用户定「排序是通用显示方式，不记某个
/// 夹」—— 换一个夹不该重新选一次，也不需要为每个夹维护一份偏好。
///
/// 为什么只有这 7 项（4 类）：用户选的是 1 默认 / 2 名称 / 3 加入时间 /
/// 6 已下载优先；名称、加入时间、下载各给正反两向，默认一项，共 7 个单选值。
/// 不额外加「作者」等未选的排序，避免菜单膨胀。
///
/// 它**只决定展示顺序**：不写库、不改 `display_order`；默认项就是收藏夹原顺序
/// （`getAllComics` 的返回顺序）。相同键用原下标做 tie-break（稳定排序），
/// 这样「默认」与切换往返都不会打乱原顺序。
enum LocalFavoritesSort {
  /// 收藏夹原顺序（DB 的 `display_order`）。
  defaultOrder,

  /// 名称升序：Unicode 字面比较（[String.compareTo]），不做拼音。
  nameAsc,

  /// 名称降序。
  nameDesc,

  /// 加入时间新→旧（`FavoriteItem.time`）。
  timeNewestFirst,

  /// 加入时间旧→新。
  timeOldestFirst,

  /// 已下载优先。
  downloadedFirst,

  /// 未下载优先。
  notDownloadedFirst,
}

/// 排序偏好的 prefs 键。值是 [LocalFavoritesSort.name]；未知/缺失回落默认。
const String localFavoritesSortPrefKey = 'local_favorites_sort';

/// 排序菜单的显示文案（7 项，顺序即菜单顺序）。
String localFavoritesSortLabel(LocalFavoritesSort sort) => switch (sort) {
      LocalFavoritesSort.defaultOrder => '默认',
      LocalFavoritesSort.nameAsc => '名称 ↑',
      LocalFavoritesSort.nameDesc => '名称 ↓',
      LocalFavoritesSort.timeNewestFirst => '加入时间 新→旧',
      LocalFavoritesSort.timeOldestFirst => '加入时间 旧→新',
      LocalFavoritesSort.downloadedFirst => '已下载优先',
      LocalFavoritesSort.notDownloadedFirst => '未下载优先',
    };

/// 读全局排序偏好；缺失或读不到时回落「默认」（不让偏好读取失败影响收藏页）。
Future<LocalFavoritesSort> loadLocalFavoritesSort() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(localFavoritesSortPrefKey);
    for (final sort in LocalFavoritesSort.values) {
      if (sort.name == raw) return sort;
    }
    return LocalFavoritesSort.defaultOrder;
  } catch (_) {
    return LocalFavoritesSort.defaultOrder;
  }
}

/// 写全局排序偏好。失败只静默（下次进入仍按已存值/默认显示，不影响当前展示）。
Future<void> saveLocalFavoritesSort(LocalFavoritesSort sort) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(localFavoritesSortPrefKey, sort.name);
  } catch (_) {
    // 偏好写失败不打断交互：当前会话已生效，下次回落旧值/默认。
  }
}

/// 比较两个条目的「加入时间」。
///
/// `FavoriteItem.time` 由 `getCurTime()` 写成 `yyyy-MM-dd HH:mm:ss`（本地时间、
/// 定宽），字典序与时间序一致；仍优先按 [DateTime.tryParse] 解析，解析不了再退回
/// 字符串比较，避免旧数据里的异常时间戳把排序打乱。
int compareFavoriteTime(FavoriteItem a, FavoriteItem b) {
  final at = DateTime.tryParse(a.time);
  final bt = DateTime.tryParse(b.time);
  if (at != null && bt != null) {
    return at.compareTo(bt);
  }
  return a.time.compareTo(b.time);
}

int _compareDownloaded(bool a, bool b) => (a ? 0 : 1).compareTo(b ? 0 : 1);

/// 按 [sort] 返回**新的**展示顺序列表，不修改入参、不触碰数据库。
///
/// [isDownloaded] 由调用方注入，口径必须与 `LocalFavoriteTile` 的「已下载」徽标
/// 一致（`candidateDownloadIds()` 是否在当前本地库命中）—— 排序与徽标不能各判
/// 各的，否则「已下载优先」排出来的第一条可能没有「已下载」角标。
///
/// 稳定性：先按排序键比较，键相同一律用原下标升序兜底（Dart 的 [List.sort] 本身
/// 不保证稳定），因此默认顺序与同键条目的相对顺序始终不变。
List<FavoriteItem> sortLocalFavoriteItems(
  List<FavoriteItem> items,
  LocalFavoritesSort sort, {
  required bool Function(FavoriteItem item) isDownloaded,
}) {
  if (sort == LocalFavoritesSort.defaultOrder || items.length < 2) {
    return List<FavoriteItem>.of(items);
  }
  final indexed = <({FavoriteItem item, int index})>[
    for (var i = 0; i < items.length; i++) (item: items[i], index: i),
  ];
  int compare(FavoriteItem a, FavoriteItem b) {
    switch (sort) {
      case LocalFavoritesSort.defaultOrder:
        return 0;
      case LocalFavoritesSort.nameAsc:
        // 字面比较（Unicode），不做拼音/忽略大小写——用户选的是「名称」字面序。
        return a.name.compareTo(b.name);
      case LocalFavoritesSort.nameDesc:
        return b.name.compareTo(a.name);
      case LocalFavoritesSort.timeNewestFirst:
        return compareFavoriteTime(b, a);
      case LocalFavoritesSort.timeOldestFirst:
        return compareFavoriteTime(a, b);
      case LocalFavoritesSort.downloadedFirst:
        return _compareDownloaded(isDownloaded(a), isDownloaded(b));
      case LocalFavoritesSort.notDownloadedFirst:
        return _compareDownloaded(isDownloaded(b), isDownloaded(a));
    }
  }

  indexed.sort((x, y) {
    final byKey = compare(x.item, y.item);
    if (byKey != 0) return byKey;
    // 稳定排序：相同键保持原顺序。
    return x.index.compareTo(y.index);
  });
  return <FavoriteItem>[for (final entry in indexed) entry.item];
}
