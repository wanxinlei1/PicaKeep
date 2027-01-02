import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:io' show File;

import 'package:flutter/rendering.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart' show ComicSource;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/foundation/app_runtime_mode.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/download_export/download_export.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/archive/archive_password_store.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/cover_decode_target.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart';
import 'package:picakeep/foundation/local_search_core.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/remote_library_event_channel.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:picakeep/foundation/service_data_source.dart';
import 'package:picakeep/foundation/trash.dart';
import 'package:picakeep/foundation/ui_mode.dart';
import 'package:picakeep/foundation/venera_import_marker.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/tools/translations.dart';
import 'downloading/downloading_page.dart';
import 'package:picakeep/components/comic_selection_frame.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/local_search/local_search_controller.dart';
import 'package:picakeep/components/local_search/local_search_field.dart';
import 'package:picakeep/components/local_search/local_search_suggestion.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_highlight.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_reveal.dart';
import 'package:picakeep/components/scrollable.dart';
import 'package:picakeep/components/layout.dart';
import 'package:picakeep/components/library_view_selector.dart';
import 'package:picakeep/components/components.dart';
import 'package:picakeep/components/archive_password_dialog.dart';
import 'package:picakeep/components/window_frame.dart';
import 'package:picakeep/tools/read_history_helper.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'local_comic_detail_page.dart';
import 'favorites/local_folder_copy_sheet.dart';
import 'package:picakeep/pages/share_plaza/plaza_destination.dart';
import 'package:picakeep/pages/share_plaza/plaza_entry.dart';
import 'search_location.dart';

part 'download_page_logic_loading.dart';
part 'download_page_logic_cover.dart';
part 'download_page_logic_actions.dart';
part 'download_page_logic_view.dart';
part 'download_page_location.dart';

ImageProvider<Object> _unwrapCoverDisplayProvider(
    ImageProvider<Object> provider) {
  var source = provider;
  while (true) {
    if (source is CoverDecodeTarget) {
      source = source.imageProvider;
    } else if (source is ResizeImage) {
      source = source.imageProvider;
    } else {
      return source;
    }
  }
}

Future<RemoteLibraryComicItem?> _ensureRemoteArchiveUnlockedFor(
  BuildContext context,
  RemoteLibraryComicItem item,
) async {
  if (!item.needsArchivePassword) {
    return item;
  }
  final result = await showArchivePasswordDialog(
    context: context,
    archivePath: item.remotePath,
    archiveFileName: item.name,
    format: item.archiveFormat,
    allowAddToDefaults: false,
    onVerify: (password) => item.client.unlockArchive(item.id, password),
  );
  if (result == null) {
    return null;
  }
  item.archivePasswordMatched = true;
  try {
    return (await item.client.fetchItemDetail(item.id))
        .copyWith(archivePasswordMatched: true);
  } catch (_) {
    return item.copyWith(archivePasswordMatched: true);
  }
}

void _toComicInfoPage(DownloadedItem comic) {
  if (comic is RemoteLibraryRootItem) {
    App.pushInner(
      () => DownloadPage(
        remoteRootId: comic.root.id,
        title: comic.name,
      ),
    );
    return;
  }
  App.pushInner(() => LocalComicDetailPage(comic: comic));
}

extension ReadComic on DownloadedItem {
  Future<void> read({int? ep, int? page, BuildContext? context}) async {
    final contextNavigator = context == null ? null : Navigator.of(context);
    DownloadedItem itemToRead = this;
    if (this is RemoteLibraryComicItem) {
      final item = this as RemoteLibraryComicItem;
      final unlockContext = context ?? App.globalContext;
      if (item.needsArchivePassword && unlockContext == null) {
        return;
      }
      if (unlockContext != null) {
        final unlocked = await _ensureRemoteArchiveUnlockedFor(
          unlockContext,
          item,
        );
        if (unlocked == null) {
          return;
        }
        itemToRead = unlocked;
      }
    }
    await ensureHistoryBeforeRead(itemToRead);
    if (contextNavigator != null) {
      if (!contextNavigator.mounted) {
        return;
      }
      await contextNavigator.push(
        AppPageRoute(
          builder: (context) =>
              itemToRead.createReadingPage(ep: ep, page: page),
        ),
      );
    } else {
      await App.pushInner(
          () => itemToRead.createReadingPage(ep: ep, page: page));
    }
  }
}

/// 远程已下载条目的轻量搜索代理。
///
/// `localDownloadedItemSearchTerms` 内部会调 `toJson()`；而
/// `RemoteLibraryComicItem.toJson()` 会序列化全部 episodes（大条目数百页），
/// 在每次按键过滤时对列表里的每个远程条目各来一次会明显卡顿，旧实现就为此
/// 单独绕开了远程条目的全量 JSON。这里只代理搜索需要的字段，并把
/// `displayId` / `remotePath` 分别映射到共享核心会读取的 `comicId` /
/// `directory` 键——这两个远程专有标识不在 `localDownloadedItemSearchTerms`
/// 直接读取的 `DownloadedItem` 字段里。
///
/// 只用于 [_matchesDownloadedItemForSearch]，不参与渲染与阅读。
class _RemoteDownloadedSearchItem extends DownloadedItem {
  _RemoteDownloadedSearchItem(this._source);

  final RemoteLibraryComicItem _source;

  @override
  DownloadType get type => _source.type;

  @override
  String get name => _source.name;

  @override
  List<String> get eps => const [];

  @override
  List<int> get downloadedEps => const [];

  @override
  String get id => _source.remoteId;

  @override
  String get subTitle => _source.subTitle;

  @override
  double? get comicSize => _source.comicSize;

  @override
  set comicSize(double? value) {}

  @override
  List<String> get tags => _source.metadataTags;

  @override
  String get sourceDisplayName => _source.sourceDisplayName;

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': _source.remoteId,
        'comicId': _source.displayId,
        'directory': _source.remotePath,
        'name': _source.name,
        'subtitle': _source.subTitle,
        'tags': _source.metadataTags,
      };

  @override
  Widget createReadingPage({int? ep, int? page}) =>
      throw UnsupportedError('远程搜索代理不用于阅读');
}

/// 下载页搜索的统一入口：本地与远程 item 都走 `matchesLocalDownloadedItem`。
///
/// 远程条目先包一层轻量代理，避开 `toJson()` 的全量 episodes 序列化；
/// 本地条目直接交给共享核心。别名由调用方按关键词反查后传入。
bool _matchesDownloadedItemForSearch(
  DownloadedItem item,
  String keyword,
  List<String> aliases,
) {
  final searchItem =
      item is RemoteLibraryComicItem ? _RemoteDownloadedSearchItem(item) : item;
  return matchesLocalDownloadedItem(searchItem, keyword, aliases: aliases);
}

String _downloadedItemAuthor(DownloadedItem item) {
  if (item is LocalLibraryComicItem) {
    final raw = item.sourceRowJson?.trim() ?? '';
    if (raw.isNotEmpty) {
      return resolveDownloadedAuthorsFromRecord(
        item.originalId,
        raw,
        fallback: item,
      ).join(', ');
    }
    if (item.type == DownloadType.ehentai ||
        item.type == DownloadType.nhentai) {
      return '';
    }
  }
  return resolveDownloadedAuthors(item).join(', ');
}

List<String> _downloadedItemTags(DownloadedItem item) {
  if (item.tags.isNotEmpty) {
    return item.tags;
  }
  try {
    final json = item.toJson();
    for (final key in const ['tags', 'tagList', 'metadataTags']) {
      final raw = json[key];
      if (raw is List) {
        final values = raw
            .map((entry) => entry.toString().trim())
            .where((entry) => entry.isNotEmpty)
            .toList(growable: false);
        if (values.isNotEmpty) {
          return values;
        }
      }
    }
    final comicItem = json['comicItem'];
    if (comicItem is Map) {
      for (final key in const ['tags', 'tagList']) {
        final raw = comicItem[key];
        if (raw is List) {
          final values = raw
              .map((entry) => entry.toString().trim())
              .where((entry) => entry.isNotEmpty)
              .toList(growable: false);
          if (values.isNotEmpty) {
            return values;
          }
        }
      }
    }
  } catch (_) {}
  return const <String>[];
}

List<String> _downloadedItemDisplayTags(DownloadedItem item) {
  final values = _downloadedItemTags(item)
      .map((tag) => translatePrefixedTagLabel(tag).trim())
      .where((tag) => tag.isNotEmpty)
      .toList(growable: false);
  return values;
}

/// 用 venera 标记表的键口径取 id。
///
/// 标记表主键是 venera `download` 表的 `id` 列（`venera_<sha1 前 16>`，
/// 见 `VeneraImportStaging._workId`），而新本地库条目的 `item.id` 是复合形态
/// （`local_download::<source>::venera_xxx`）—— 直接拿 `item.id` 查永远命中不了。
/// 扫描期把 db 的 `id` 列原样存进了 `originalId`（`local_library_scan.dart` 的
/// `originalId: rawId`），这里就以它为准。
///
/// 其余条目（老库 / 远程项）没有本地 venera 记录，退回 `id` 不会命中，行为不变。
String _veneraMarkLookupId(DownloadedItem item) {
  if (item is LocalLibraryComicItem) {
    final originalId = item.originalId.trim();
    if (originalId.isNotEmpty) {
      return originalId;
    }
  }
  return item.id;
}

/// 已下载页展示的来源文案。
///
/// [veneraMarks] 是本页从 venera 暂存库读到的覆盖标记（见
/// [loadVeneraMarks]）。为 null、或其中没有该条目时，输出与改造前完全一致。
///
/// 为什么不在这里直接返回类型名兜底：三类来源判据（字段 / json 白名单 /
/// 下载类型）的既有顺序原样保留在 [_downloadedItemSourceLabel] 里，本函数只负
/// 责在结果上挂「覆盖但缺标签」这一个后缀 —— 后缀和来源解析分开，才不会为了
/// 加后缀在三个 return 前各写一遍。
///
/// ⚠️ `-缺` 只允许在本页的展示层产生，**不要**下沉到
/// `DownloadedItem.sourceDisplayName` getter：那个 getter 被已丢失 / 回收站 /
/// 服务端 / 搜索 / AI 六处消费，把导入状态写进去会污染全应用。
String _downloadedItemSource(
  DownloadedItem item, [
  Map<String, VeneraMark>? veneraMarks,
]) {
  final source = _downloadedItemSourceLabel(item);
  final mark = veneraMarks?[_veneraMarkLookupId(item)];
  return downloadedItemSourceWithVeneraCoverage(
    source,
    covered: mark?.covered ?? false,
    hasTags: item.tags.any((tag) => tag.trim().isNotEmpty),
  );
}

/// 已下载页来源文案的「-缺」后缀判定（124.23）。
///
/// 「覆盖」= 导入时能匹配到源、但当时拿不到标签 → 来源可信、元数据不全；加
/// `-缺` 是让用户在已下载页一眼看出该去补标签，而不是去工具页逐条核对。
///
/// 但 `covered` 是**导入时的静态标记**（marks 表），更新信息 / 匹配成功都不会改它：
/// 信息补齐（已有标签）之后还挂着 `-缺` 就成了**陈旧提示**（用户 12-26 19:21
/// 真机截图：「为什么还是缺啊，不是已经更新信息了吗」）。所以展示层按「已有标签」
/// 判已补全：有标签（非空白）→ 不再加 `-缺`；仍无标签 → 照旧加。
String downloadedItemSourceWithVeneraCoverage(
  String source, {
  required bool covered,
  required bool hasTags,
}) {
  if (!covered || hasTags) return source;
  return '$source-缺';
}

/// 既有的来源解析顺序：字段 → json 白名单三键 → 下载类型名。
String _downloadedItemSourceLabel(DownloadedItem item) {
  final direct = item.sourceDisplayName.trim();
  if (direct.isNotEmpty) {
    return resolveDownloadedSourceDisplayName(direct);
  }
  try {
    final json = item.toJson();
    for (final key in const [
      'sourceDisplayName',
      'metadataSourceDisplayName',
      'sourceTitle'
    ]) {
      final value = json[key]?.toString().trim();
      if (value != null && value.isNotEmpty) {
        return resolveDownloadedSourceDisplayName(value);
      }
    }
  } catch (_) {}
  return downloadTypeDisplayName(item.type);
}

/// 把「源 key 样的来源名」映射回该源的显示名（124.24）。
///
/// 导入的 venera 下载行把 `sourceName` 写成 `sourceKey`（`custom_js_wnacg` /
/// `nhentai`）→ `CustomDownloadedItem.sourceDisplayName` 原样返回 → 已下载页就
/// 显示成 key；而正常下载的条目显示的是「绅士漫画」「NHentai」这类显示名
/// （用户 12-27 双机对比截图）。这里按同样口径换回来：
/// ① 内置源 key → [downloadTypeDisplayName]（`nhentai` → `NHentai`）；
/// ② JS 自定源 key → 该源注册的显示名（`custom_js_wnacg` → `绅士漫画`）；
/// ③ 都不是 → 原样返回（已经是显示名的、「Venera 导入」等）。
String resolveDownloadedSourceDisplayName(String label) {
  final raw = label.trim();
  if (raw.isEmpty) return label;
  for (final type in DownloadType.values) {
    if (sourceKeyForDownloadType(type) == raw) {
      return downloadTypeDisplayName(type);
    }
  }
  try {
    final name = ComicSource.find(raw)?.name.trim() ?? '';
    if (name.isNotEmpty) return name;
  } catch (_) {}
  return label;
}

String _downloadedItemSizeText(DownloadedItem item) {
  final size = item.comicSize;
  return size != null ? '${size.toStringAsFixed(2)}MB' : '未知大小'.tl;
}

class _DownloadedTileViewModel {
  const _DownloadedTileViewModel({
    required this.author,
    required this.type,
    required this.tags,
    required this.size,
    this.readingHistoryOverride,
    this.readingHistoryResolved = false,
    this.isFavoriteOverride,
  });

  final String author;
  final String type;
  final List<String> tags;
  final String size;
  final History? readingHistoryOverride;
  final bool readingHistoryResolved;
  final bool? isFavoriteOverride;

  _DownloadedTileViewModel withFavorite(bool value) => _DownloadedTileViewModel(
        author: author,
        type: type,
        tags: tags,
        size: size,
        readingHistoryOverride: readingHistoryOverride,
        readingHistoryResolved: readingHistoryResolved,
        isFavoriteOverride: value,
      );
}

enum _DownloadedLibraryView {
  local,
  aggregate,
  remote,
}

String _downloadedLibraryViewLabel(_DownloadedLibraryView view) {
  switch (view) {
    case _DownloadedLibraryView.local:
      return '本地已下载';
    case _DownloadedLibraryView.aggregate:
      return '聚合';
    case _DownloadedLibraryView.remote:
      return '远程 · 已下载';
  }
}

/// 档位图标（36 号）：与图集页的三个图标**逐字相同**，
/// 让"文件夹=本地 / 层叠=聚合 / 云=远程"在全应用是同一套视觉语言。
IconData _downloadedLibraryViewIcon(_DownloadedLibraryView view) {
  switch (view) {
    case _DownloadedLibraryView.local:
      return Icons.folder_outlined;
    case _DownloadedLibraryView.aggregate:
      return Icons.layers_outlined;
    case _DownloadedLibraryView.remote:
      return Icons.cloud_outlined;
  }
}

_DownloadedLibraryView _downloadedLibraryViewFromSetting(String value) {
  switch (normalizeDownloadedLibraryView(value)) {
    case 'aggregate':
      return _DownloadedLibraryView.aggregate;
    case 'remote':
      return _DownloadedLibraryView.remote;
    case 'local':
    default:
      return _DownloadedLibraryView.local;
  }
}

String _downloadedLibraryViewToSetting(_DownloadedLibraryView view) {
  switch (view) {
    case _DownloadedLibraryView.aggregate:
      return 'aggregate';
    case _DownloadedLibraryView.remote:
      return 'remote';
    case _DownloadedLibraryView.local:
      return 'local';
  }
}

class _DownloadedPageComicTile extends DownloadedComicTile {
  const _DownloadedPageComicTile({
    required this.comicId,
    required super.name,
    required super.author,
    required super.imagePath,
    super.imageProvider,
    super.onCoverReady,
    super.readingHistoryOverride,
    super.readingHistoryResolved,
    super.isFavoriteOverride,
    super.coverObservationId,
    required super.type,
    required super.tag,
    required super.size,
    required super.onTap,
    required super.onLongTap,
    required super.onSecondaryTap,
  }) : super(
          optimizeCoverDecode: true,
          maxTagRows: 2,
        );

  final String comicId;

  @override
  String? get comicID => comicId;
}

class _DownloadedLoadIssue {
  const _DownloadedLoadIssue({
    required this.title,
    required this.detail,
    this.timedOut = false,
  });

  final String title;
  final String detail;
  final bool timedOut;
}

class _DownloadedLoadResult {
  const _DownloadedLoadResult({
    this.items = const <DownloadedItem>[],
    this.issue,
  });

  final List<DownloadedItem> items;
  final _DownloadedLoadIssue? issue;
}

// 43 号：`_localLoadTimeout`（8 秒）已移除 —— 本地分支现在恒走新本地库，
// 要真实列目录（必要时走特权通道），8 秒不够，统一改用 20 秒宽限
// （见 `download_page_logic_loading.dart` 的 `_loadLocalBranch`）。
const Duration _remoteLoadTimeout = Duration(seconds: 10);

class DownloadPageLogic extends StateController {
  DownloadPageLogic({
    this.remoteRootId,
    this.pageTitle,
    bool forceLocal = false,
  }) {
    if (remoteRootId?.trim().isNotEmpty == true) {
      _view = _DownloadedLibraryView.remote;
    } else if (forceLocal) {
      _view = _DownloadedLibraryView.local;
    } else {
      _view = _downloadedLibraryViewFromSetting(
        appdata.settings[downloadedLibraryViewSettingIndex],
      );
    }
  }

  final String? remoteRootId;
  final String? pageTitle;
  final RemoteLibraryDataSource _remoteDataSource =
      const RemoteLibraryDataSource();
  final Map<String, ImageProvider<Object>> _coverImageProviders = {};
  final Map<String, _DownloadedTileViewModel> _tileViewModels = {};

  /// venera 导入覆盖标记（下载记录 id → 标记），每次 [reload] 在构建列表前读一次。
  ///
  /// 为什么缓存在逻辑对象上、而不是随每条列表数据下发：
  /// `DownloadedItem` 是 foundation 层的公共类型，给它加 marks 字段会牵动全应用，
  /// 而 marks 只是**本页的展示状态** —— 由本页的卡片与详情头消费，随 reload
  /// 整体替换即可。同 library 的 part 文件（`download_page_logic_cover.dart`）
  /// 直接读这个字段来补 `-缺` 后缀，不必把 Map 一路穿进每个 tile 的构造参数。
  ///
  /// 默认空 Map：未配置暂存根、库/表不存在或读取失败时，来源文案与
  /// 「未覆盖」过滤都按「无标记」降级，页面照常展示。
  Map<String, VeneraMark> _veneraMarks = const <String, VeneraMark>{};
  final Set<String> _queuedCoverIds = <String>{};
  // 解析结果为「无封面」的 managed 下载项 id：其源目录没有任何可用封面
  // （cover.* 全部命中失败、剧集图片枚举也为空），resolveCoverPathForItem 每次都
  // 返回 null 且不写缓存。若不记忆，列表折返时它们会被反复重新入队、每次重走
  // ~11 次 root 特权通道（exists×8 + listDir×3），造成滚动期周期性卡顿。记下后
  // 只渲染占位图标、不再触发通道。reload 时随队列一起清空，真正刷新仍会重试。
  final Set<String> _coverResolveFailedIds = <String>{};
  final Queue<LocalLibraryComicItem> _coverResolveQueue =
      Queue<LocalLibraryComicItem>();
  bool _coverResolveQueueRunning = false;
  bool _coverRefreshScheduled = false;
  bool _isScrollInteracting = false;
  bool _pendingCoverRefresh = false;
  bool shizukuRestricted = false;
  Timer? _scrollIdleTimer;

  /// 已下载页搜索控制器（与本地搜索页共用同一实现）。
  ///
  /// `debounce` 模式：输入 280ms 后自动过滤；`onSearch` 只负责把关键词交给
  /// [find]，数据源（本地 + 远程）与 `_searchRevision` 都由本页保持。
  late final LocalSearchController _searchController = LocalSearchController(
    triggerMode: LocalSearchTriggerMode.debounce,
    smartMatchEnabled: () => appdata.localSearchSmartMatch,
  )..onSearch = _applySharedSearch;

  /// 建议 chips 的缓存来源：`baseComics` 换了一批才重建，避免每次 reload 重扫。
  List<DownloadedItem>? _searchChipsSource;

  /// 标签翻译表变化监听（中文建议 / 别名反查依赖表就绪）。
  ///
  /// 同时充当「页面是否还活着」的标记——[DownloadPageLogic] 是
  /// `StateController` 不是 `State`，没有 `mounted`；`unbindLocalDataRefresh()`
  /// 会把它置回 null。见 [ensureSearchTagTranslationsLoaded]。
  VoidCallback? _searchTagTranslationListener;

  LocalSearchController get searchController => _searchController;

  bool loading = true;
  bool selecting = false;
  int selectedNum = 0;
  var selected = <bool>[];
  var comics = <DownloadedItem>[];
  var baseComics = <DownloadedItem>[];
  bool searchMode = false;
  bool searchInit = false;
  String keyword = "";
  String keyword_ = "";

  /// 搜索过滤任务序号：连续输入时旧任务返回后按此丢弃，防止慢查询覆盖新结果。
  /// 与 `LocalSearchPage._search` 的 `_searchRevision` 同一模式。
  int _searchRevision = 0;

  /// 上一次实际提交过滤的别名列表：`find` 的短路必须同时比较关键词与别名，
  /// 否则「同关键词但别名变化」（如作者点击后表晚到重算 artist 别名）会被
  /// 丢弃。
  List<String> _lastAppliedAliases = const <String>[];
  VoidCallback? _localDataListener;
  VoidCallback? _serviceStateListener;
  StreamSubscription<List<FavGroup>>? _favoriteSubscription;
  Timer? _favoriteRefreshTimer;
  bool _favoriteRefreshPending = false;
  int _favoriteBindingGeneration = 0;
  int _favoriteLoadsInProgress = 0;
  bool _isRefreshingFromLocalData = false;
  bool _pendingRefreshAfterSelection = false;
  bool _isDeletingItems = false;
  int _deleteProgressCurrent = 0;
  int _deleteProgressTotal = 0;
  String _deleteProgressActionLabel = '';
  _DownloadedLibraryView _view = _DownloadedLibraryView.local;
  bool remoteAvailable = false;
  bool _forceRemoteRefreshOnNextReload = false;
  _DownloadedLoadIssue? _loadIssue;
  DateTime? _lastManualRemoteRefreshAt;

  /// 退出多选：清掉选择态并通知界面刷新。
  ///
  /// 三处共用同一份清空写法（顶栏 ✕ 关闭按钮、系统返回键、以及将来任何新入口）：
  /// 以前这段只以内联形式写在 `_buildAppbar` 的 `IconButton.onPressed` 里，
  /// 返回键要复用就只能复制一遍，两份迟早漂移（漏 `update()` 那条分支就会
  /// "数据清了但界面还显示已选 N 个"）。
  ///
  /// 逐项含义：
  /// - `selecting = false`：退出多选栏；
  /// - `selectedNum = 0`：计数归零（顶栏标题与 FAB 都读它）；
  /// - 逐位置置 false（不是 `selected = []`）：保留列表长度，下一次长按/点选
  ///   仍按原位置写，不会因为长度变短而越界；
  /// - `update()`：`StateBuilder` 的重建信号，非 setState。
  void exitSelection() {
    selecting = false;
    selectedNum = 0;
    for (int i = 0; i < selected.length; i++) {
      selected[i] = false;
    }
    update();
    if (_pendingRefreshAfterSelection) {
      _pendingRefreshAfterSelection = false;
      unawaited(_refreshFromNotifier());
    }
  }

  @override
  void refresh() {
    if (_isDeletingItems) {
      _forceRemoteRefreshOnNextReload = true;
      return;
    }
    if (CoverObservation.enabled) {
      CoverObservation.record(
        'download-page',
        'refresh',
        detail: _view.name,
        count: baseComics.length,
        versions: 'local=${App.localDataVersion.value} '
            'svcCfg=${App.serviceConfigVersion.value} '
            'svcRun=${App.serviceRuntimeVersion.value}',
      );
    }
    searchMode = false;
    _searchController.reset();
    _searchChipsSource = null;
    selecting = false;
    selectedNum = 0;
    selected = <bool>[];
    comics = <DownloadedItem>[];
    baseComics = <DownloadedItem>[];
    _tileViewModels.clear();
    _queuedCoverIds.clear();
    _coverResolveQueue.clear();
    _coverResolveFailedIds.clear();
    _coverResolveQueueRunning = false;
    _coverRefreshScheduled = false;
    _loadIssue = null;
    loading = true;
    update();
    unawaited(_reloadVisibleComics());
    unawaited(_checkShizukuRestriction());
  }

  @override
  void dispose() {
    unbindLocalDataRefresh();
    _scrollIdleTimer?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _checkShizukuRestriction() async {
    if (!App.isAndroid) return;
    final shizukuEnabled = normalizeAndroidShizukuMode(
          appdata.settings[androidShizukuModeSettingIndex],
        ) ==
        '1';
    if (!shizukuEnabled) {
      if (shizukuRestricted) {
        shizukuRestricted = false;
        update();
      }
      return;
    }
    bool hasPermission;
    try {
      hasPermission = await const MethodChannel(
            'shiki.picakeep/storage_access',
          ).invokeMethod<bool>(
            'hasShizukuPermission',
            {'forceRefresh': false},
          ) ??
          false;
    } catch (_) {
      hasPermission = false;
    }
    final restricted = !hasPermission;
    if (restricted != shizukuRestricted) {
      shizukuRestricted = restricted;
      update();
    }
  }
}

class DownloadPage extends StatefulWidget {
  const DownloadPage({
    super.key,
    this.remoteRootId,
    this.title,
    this.forceLocal = false,
    this.location,
  });

  final String? remoteRootId;
  final String? title;
  final bool forceLocal;

  /// 新开已下载页定位一组搜索结果。会话归原始搜索页持有。
  final SearchLocationSession? location;

  @override
  State<DownloadPage> createState() => _DownloadPageState();
}

class _DownloadPageState extends State<DownloadPage>
    with WidgetsBindingObserver {
  DownloadPageLogic? _logic;

  // A 的内嵌搜索可以打开 B，B 里还可以重新搜索再打开 C。各页单独持有
  // 控制器和注册标记，关闭中间页也不能注销另一页的列表状态。
  final _logicTag = Object();
  final _locationScroll = ScrollController(keepScrollOffset: false);
  final _locationGridKey = GlobalKey();
  final _locationKeys = OperationQueueTargetKeys();
  final _locationHighlights = OperationQueueHighlightController();
  final _locationFlashDelay = SearchLocationFlashDelay();
  int? _handledLocationSerial;
  bool _wasCurrentRoute = false;
  bool _hasActivatedOnce = false;

  void _refreshRemoteIfNeeded() {
    final logic = _logic;
    if (logic == null || !logic.shouldAutoRefreshOnResume) {
      return;
    }
    RemoteLibraryEventChannel.instance.onRemotePageActivated();
    logic.forceRemoteRefresh();
  }

  void _syncCurrentRouteState() {
    final route = ModalRoute.of(context);
    final isCurrent = route?.isCurrent ?? false;
    if (!isCurrent) {
      if (_wasCurrentRoute && CoverObservation.enabled) {
        CoverObservation.record('download-page', 'route', detail: 'inactive');
      }
      _wasCurrentRoute = false;
      return;
    }
    if (_wasCurrentRoute) {
      return;
    }
    _wasCurrentRoute = true;
    if (CoverObservation.enabled) {
      CoverObservation.record('download-page', 'route', detail: 'active');
    }
    RemoteLibraryEventChannel.instance.onRemotePageActivated();
    if (_hasActivatedOnce) {
      return;
    }
    _hasActivatedOnce = true;
  }

  void _handleLocationSessionChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    widget.location?.addListener(_handleLocationSessionChanged);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(covariant DownloadPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.location, widget.location)) {
      oldWidget.location?.removeListener(_handleLocationSessionChanged);
      widget.location?.addListener(_handleLocationSessionChanged);
      _locationFlashDelay.cancel();
      _locationHighlights.clear();
      _handledLocationSerial = null;
    }
  }

  @override
  void dispose() {
    widget.location?.removeListener(_handleLocationSessionChanged);
    _locationFlashDelay.cancel();
    _locationScroll.dispose();
    _locationHighlights.dispose();
    _locationKeys.clear();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshRemoteIfNeeded();
      _logic?._checkShizukuRestriction();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (CoverObservation.enabled) {
      CoverObservation.record(
        'download-page',
        'build',
        count: _logic?.baseComics.length,
        versions: 'local=${App.localDataVersion.value} '
            'svcCfg=${App.serviceConfigVersion.value} '
            'svcRun=${App.serviceRuntimeVersion.value}',
      );
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _syncCurrentRouteState();
      }
    });
    return StateBuilder<DownloadPageLogic>(
      tag: _logicTag,
      init: DownloadPageLogic(
        remoteRootId: widget.remoteRootId,
        pageTitle: widget.title,
        forceLocal: widget.forceLocal || widget.location != null,
      ),
      initState: (logic) {
        _logic = logic;
        logic.bindLocalDataRefresh();
        logic.refresh();
      },
      dispose: (logic) {
        if (identical(_logic, logic)) {
          _logic = null;
        }
        logic.unbindLocalDataRefresh();
        // `DownloadPageLogic.dispose()` 不由 StateBuilder 自动调用；共享搜索
        // 控制器持有 TextEditingController/Timer，必须在这里显式释放。
        logic.searchController.dispose();
      },
      builder: (logic) {
        _logic = logic;
        _scheduleLocation(logic);
        // loading 态不再整页替换成转圈（那样会盖住 AppBar 与视图选择器，
        // 切远程档时整屏一片转圈）。改为始终渲染正常骨架，由 _buildComics
        // 在 loading && 无数据时只让列表区显示转圈。
        Widget page = Scaffold(
          floatingActionButton: _buildFAB(context, logic),
          body: NotificationListener<ScrollNotification>(
            onNotification: (notification) {
              if (notification is ScrollStartNotification ||
                  (notification is UserScrollNotification &&
                      notification.direction != ScrollDirection.idle)) {
                logic.setScrollInteracting(true);
              } else if (notification is ScrollEndNotification ||
                  (notification is UserScrollNotification &&
                      notification.direction == ScrollDirection.idle)) {
                logic.setScrollInteracting(false);
              }
              return false;
            },
            child: CoverMotionPageHost(
              // 页面实例身份随 `logic`：宿主 State 因整页刷新（本地数据变更触发的
              // app 级 updater）被重建时沿用已播记录，已显示卡不重播；退出再进是
              // 新的 logic，首屏入场照常只播一次（16 号 §36）。
              playedMemoryOwner: logic,
              // 只取「视图档位 + 远程根」这类稳定页面身份；不能用
              // `hashAll(全部 id)`：下载完成会新增条目，哈希变化会被误判成
              // 换范围 → resetPlayed() 清空已播集合 → 已显示的卡重播 V3 整卡
              // 入场与封面 R5（2026-11-29 实机反馈，16 号 §35）。切档/换远程
              // 根才算换范围，列表内容更新（下载完成/删除）沿用已播记录。
              itemScopeKey: Object.hash(logic._view, logic.remoteRootId),
              child: SmoothCustomScrollView(
                controller: widget.location == null ? null : _locationScroll,
                // 缓存区从 1 屏放到 2 屏：已下载列表滚动/回滚时尽量保留卡片
                // 元素，本地封面不重新读盘、卡片不重建，减少滚动卡手。
                cacheExtent: MediaQuery.of(context).size.height * 2,
                slivers: [
                  _buildAppbar(context, logic),
                  // 36 号：档位选择从内容区顶部挪到了工具栏
                  // （`_buildActions` 里的 `LibraryViewSelectorAction`），
                  // 所以这里不再有那一行 `SegmentedButton`。
                  _buildComics(context, logic),
                  // 最后一行也要能滚到右下角的定位导航和选择按钮上方。
                  if (widget.location != null && !logic.searchMode)
                    SliverToBoxAdapter(
                      child: SizedBox(
                        height: MediaQuery.paddingOf(context).bottom +
                            (widget.location!.length > 1
                                ? 208
                                : widget.location!.length == 1
                                    ? 140
                                    : 88),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
        if (logic.isDeleteOperationRunning) {
          page = Stack(
            fit: StackFit.expand,
            children: [
              page,
              Positioned.fill(
                child: _buildDeleteProgressOverlayContent(context, logic),
              ),
            ],
          );
        }
        return PopScope(
          // 返回键三态优先级：**删除进行中 > 多选中 > 正常退出**。
          // - 删除中：`canPop: false` 且回调里什么都不做（删除进度浮层正盖着页面，
          //   这时退出会让进度与"是否删完"无从确认）；
          // - 多选中：`canPop: false`，回调里先退出多选、**不 pop**——用户说的是
          //   「选中状态下返回一次应该是退出多选状态」，再按一次才退页面；
          // - 否则：`canPop: true`，交给系统正常返回。
          //
          // **判据必须是 `selecting` 而不是 `selectedNum`**（2026-11-29 实机反馈）：
          // 顶栏的多选按钮只把 `selecting` 置真、不增加 `selectedNum`（用户还没点
          // 任何一项时 `selectedNum == 0`）；用 `selectedNum == 0` 判断会让「刚进多选
          // 还没选」的返回手势直接退掉整个页面，而不是退出多选。长按进入多选恰好会
          // 顺带 `selectedNum++`，所以长按路径看起来是好的——两条路径行为不一致。
          canPop: !logic.isDeleteOperationRunning && !logic.selecting,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            if (logic.isDeleteOperationRunning) return;
            if (logic.selecting) {
              logic.exitSelection();
            }
          },
          child: page,
        );
      },
    );
  }

  Widget _buildDeleteProgressOverlayContent(
      BuildContext context, DownloadPageLogic logic) {
    final theme = Theme.of(context);
    final progressText =
        '${logic.deleteProgressCurrent}/${logic.deleteProgressTotal}';
    final isDesktop = App.isDesktop;
    final barrierColor = Color.alphaBlend(
      theme.colorScheme.primary.withValues(alpha: 0.06),
      Colors.white.withValues(alpha: 0.76),
    );
    final panelColor = Color.alphaBlend(
      theme.colorScheme.primary.withValues(alpha: 0.04),
      theme.colorScheme.surface.withValues(alpha: 0.97),
    );
    return Stack(
      children: [
        ModalBarrier(
          dismissible: false,
          color: barrierColor,
        ),
        Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: isDesktop ? 440 : 300,
              minWidth: isDesktop ? 340 : 260,
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: panelColor,
                borderRadius: BorderRadius.circular(24),
                boxShadow: [
                  BoxShadow(
                    color: theme.colorScheme.shadow.withValues(alpha: 0.08),
                    blurRadius: 24,
                    offset: const Offset(0, 10),
                  ),
                ],
                border: Border.all(
                  color:
                      theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 22,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 36,
                      height: 36,
                      child: CircularProgressIndicator(
                        strokeWidth: 3.2,
                        color: theme.colorScheme.primary,
                      ),
                    ),
                    const SizedBox(height: 16),
                    if (isDesktop)
                      Text(
                        '${logic.deleteProgressActionLabel.tl} $progressText',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: theme.colorScheme.onSurface,
                        ),
                      )
                    else ...[
                      Text(
                        logic.deleteProgressActionLabel.tl,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: theme.colorScheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        progressText,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: theme.colorScheme.primary,
                          height: 1.25,
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    Text(
                      logic.deleteProgressHint.tl,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildComics(BuildContext context, DownloadPageLogic logic) {
    final comics = logic.comics;
    if (comics.isEmpty) {
      // 加载中且尚无数据：只在列表区显示转圈，保留上方 AppBar 与视图选择器。
      // 任何档位（本地/远程/聚合）切换或首次加载都走这里，加载完成后
      // update() 刷新即显示列表，无需整页覆盖。
      if (logic.loading) {
        return const SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: CircularProgressIndicator()),
        );
      }
      return SliverToBoxAdapter(
        child: _buildEmptyState(context, logic),
      );
    }
    // 065：左右各 4 的 SliverPadding + item 的 `ComicSelectionFrame` margin 4，
    // 使屏边 = 8，与收藏夹的 `GridView.padding(left/right: 4)` + margin 4 一致。
    // 网格 delegate（item 仍 164、卡片 160）不动，`layout.dart` 零改动。
    //
    // 每项挂稳定 key + `findChildIndexCallback`：下载完成/删除会让列表增删条目并
    // 整体移位，只有按 key 复用元素，已显示卡的封面帧与动效状态才不会被重建 Flash
    // （2026-11-30 16 号 §38）。
    final indexById = <String, int>{
      for (var i = 0; i < comics.length; i++) comics[i].id: i,
    };
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      sliver: SliverGrid(
        key: widget.location == null ? null : _locationGridKey,
        delegate: SliverChildBuilderDelegate(
          childCount: comics.length,
          addAutomaticKeepAlives: false,
          addRepaintBoundaries: true,
          addSemanticIndexes: false,
          findChildIndexCallback: (key) {
            if (key is ValueKey<String>) return indexById[key.value];
            return null;
          },
          (context, index) {
            final item = comics[index];
            Widget tile = _buildItem(context, logic, index);
            if (widget.location != null &&
                _isLocalDownloadTarget(item) &&
                indexById[item.id] == index) {
              tile = OperationQueueItemHighlight(
                key: _locationKeys.keyFor(item.id),
                controller: _locationHighlights,
                targetKey: item.id,
                inset: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                radius: 16,
                child: tile,
              );
            }
            return KeyedSubtree(
              key: ValueKey<String>(item.id),
              child: tile,
            );
          },
        ),
        gridDelegate: SliverGridDelegateWithComics(
          false,
          null,
          appdata.settings[44],
        ),
      ),
    );
  }

  Widget _buildItem(BuildContext context, DownloadPageLogic logic, int index) {
    final item = logic.comics[index];
    final viewModel = logic._viewModelFor(item);
    final selected = logic.selected[index];
    final isRootItem = item is RemoteLibraryRootItem;
    final coverProvider = logic.coverImageProviderFor(item);
    final coverFile = coverProvider == null ? logic.coverFor(item) : File('');
    // 此卡闭包只留最后一个已出帧 provider；不持有 ImageStream 或解码帧。
    ImageProvider<Object>? readyDisplayProvider;
    return ComicSelectionFrame(
      selected: selected,
      radius: kComicSelectionFrameRadius,
      // `frameKey` 挂内层 `DecoratedBox`（不含 margin），因此它的 Rect 与
      // `download-card-*` 的 `ClipRRect` 完全相等。**常驻**：未选中时也在树里，
      // 只把颜色置透明 —— 不要用它判断"是否选中"。
      frameKey: ValueKey('download-selection-${item.id}'),
      child: ClipRRect(
        key: ValueKey('download-card-${item.id}'),
        borderRadius: const BorderRadius.all(
          Radius.circular(kComicSelectionFrameRadius),
        ),
        child: _DownloadedPageComicTile(
          coverObservationId: CoverObservation.enabled ? item.id : null,
          // 43 号：这里必须用"**历史 / 收藏的原始身份 id**"，不能用 `item.id`。
          //
          // 老体系的 `id` 就是裸 id（`jm123`），与阅读历史里存的目标 id 一致；
          // 而新本地库（`LocalLibraryComicItem`）的 `id` 是**复合形态**
          // （`local_download::current_download::jm123`）—— 直接用它会让
          // **阅读历史与收藏标记双双失效**
          //（卡片只消费批量准备好的历史快照）。
          //
          // 新库条目取 `originalId`（db 里的原始记录 id，如 `jm123`）
          // ——**不是** `favoriteTarget`：后者是各源的"来源标识号"，
          // 例如 jm 会被剥掉前缀变成 `123`（见 `_favoriteTargetForDownloaded`），
          // 与历史键并非同一口径。收藏侧由 `isFavoriteOverride` 单独提供。
          comicId: item is LocalLibraryComicItem ? item.originalId : item.id,
          name: item.name,
          author: viewModel.author,
          imagePath: coverFile,
          imageProvider: coverProvider,
          onCoverReady:
              item is LocalLibraryComicItem && item.isManagedDownloadItem
                  ? (provider) => readyDisplayProvider = provider
                  : null,
          readingHistoryOverride: viewModel.readingHistoryOverride,
          readingHistoryResolved: viewModel.readingHistoryResolved,
          isFavoriteOverride: viewModel.isFavoriteOverride,
          type: viewModel.type,
          tag: viewModel.tags,
          onTap: () async {
            if (logic.selecting) {
              logic.selected[index] = !logic.selected[index];
              logic.selected[index] ? logic.selectedNum++ : logic.selectedNum--;
              if (logic.selectedNum == 0) {
                logic.selecting = false;
              }
              logic.update();
            } else if (isRootItem) {
              _toComicInfoPage(item);
            } else if (item is RemoteLibraryComicItem &&
                item.needsArchivePassword) {
              final unlockedItem =
                  await _ensureRemoteArchiveUnlockedFor(context, item);
              if (!context.mounted) {
                return;
              }
              if (unlockedItem != null) {
                logic.refresh();
                _showInfo(
                  index,
                  logic,
                  context,
                  itemOverride: unlockedItem,
                );
              }
            } else {
              _showInfo(
                index,
                logic,
                context,
                initialCoverProvider:
                    item is LocalLibraryComicItem && item.isManagedDownloadItem
                        ? readyDisplayProvider
                        : null,
              );
            }
          },
          size: viewModel.size,
          onLongTap: () {
            if (logic.selecting) return;
            logic.selected[index] = true;
            logic.selectedNum++;
            logic.selecting = true;
            logic.update();
          },
          onSecondaryTap: (details) {
            _showDesktopMenu(context, logic, index, details);
          },
        ),
      ),
    );
  }

  void _showDesktopMenu(BuildContext context, DownloadPageLogic logic,
      int index, TapDownDetails details) {
    final item = logic.comics[index];
    final isRootItem = item is RemoteLibraryRootItem;
    showMenu(
      context: context,
      position: RelativeRect.fromLTRB(
        details.globalPosition.dx,
        details.globalPosition.dy,
        details.globalPosition.dx + 1,
        details.globalPosition.dy + 1,
      ),
      items: [
        PopupMenuItem(
          child: Text(isRootItem ? "打开列表".tl : "阅读".tl),
          onTap: () {
            if (isRootItem) {
              Future.delayed(const Duration(milliseconds: 120), () {
                _toComicInfoPage(item);
              });
              return;
            }
            item.read(context: context);
          },
        ),
        if (logic.canDeleteItem(item))
          PopupMenuItem(
            child: Text("删除".tl),
            onTap: () {
              Future.delayed(const Duration(milliseconds: 200), () {
                final texts = buildDeleteActionTexts(itemName: item.name);
                showDialog(
                  context: App.globalContext!,
                  builder: (ctx) => AlertDialog(
                    title: Text(texts.title.tl),
                    content: Text(texts.content.tl),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: Text("取消".tl),
                      ),
                      TextButton(
                        onPressed: () async {
                          Navigator.pop(ctx);
                          final error = await logic.deleteItems([item]);
                          if (error != null && App.globalContext != null) {
                            ScaffoldMessenger.of(App.globalContext!)
                                .showSnackBar(
                              SnackBar(content: Text(error)),
                            );
                            return;
                          }
                        },
                        child: Text(texts.confirmLabel.tl),
                      ),
                    ],
                  ),
                );
              });
            },
          ),
        PopupMenuItem(
          height: kMinInteractiveDimension,
          child: Text("导出".tl),
          onTap: () => unawaited(
            _exportComic(context, logic, logic.comics[index]),
          ),
        ),
        PopupMenuItem(
          height: kMinInteractiveDimension,
          child: Text("导出清单".tl),
          onTap: () => unawaited(
            _exportComicManifest(context, logic, logic.comics[index]),
          ),
        ),
        PopupMenuItem(
          child: Text("查看漫画详情".tl),
          onTap: () {
            Future.delayed(const Duration(milliseconds: 300), () {
              _toComicInfoPage(logic.comics[index]);
            });
          },
        ),
        PopupMenuItem(
          child: Text("复制路径".tl),
          onTap: () {
            Future.delayed(const Duration(milliseconds: 300), () {
              var path = logic.pathFor(logic.comics[index]);
              Clipboard.setData(ClipboardData(text: path));
            });
          },
        ),
      ],
    );
  }

  Future<void> _exportComic(
    BuildContext context,
    DownloadPageLogic logic,
    DownloadedItem comic,
  ) {
    return _exportItems(
      context,
      logic,
      [comic],
      includeContent: true,
    );
  }

  Future<void> _exportComicManifest(
    BuildContext context,
    DownloadPageLogic logic,
    DownloadedItem comic,
  ) {
    return _exportItems(
      context,
      logic,
      [comic],
      includeContent: false,
    );
  }

  Future<void> _exportItems(
    BuildContext context,
    DownloadPageLogic logic,
    Iterable<DownloadedItem> items, {
    required bool includeContent,
  }) async {
    final snapshot = List<DownloadedItem>.unmodifiable(items);
    if (snapshot.isEmpty) return;
    if (!includeContent &&
        snapshot.any((item) => item is RemoteLibraryRootItem)) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('远程目录不是漫画，不能导出清单')),
      );
      return;
    }
    try {
      final requests = await Future.wait(
        snapshot.map(
          (item) => DownloadExportRequestFactory.fromItem(
            item,
            // Remote requests deliberately ignore this value. It is only a
            // local fallback for legacy DownloadedItem records.
            fallbackPath: logic.pathFor(item),
            translateTag: translatePrefixedTagLabel,
          ),
        ),
      );
      if (!context.mounted) return;
      // 导出偏好（默认字段 + 样式）走 SharedPreferences，不占 settings 227 槽。
      final prefs = await readDownloadExportPreferences();
      if (!context.mounted) return;
      final page = includeContent
          ? DownloadExportProgressPage(
              requests: requests,
              fields: DownloadExportFieldConfiguration.compact(),
              includeContent: true,
              style: prefs.style,
            )
          : DownloadExportFieldConfigPage(
              requests: requests,
              initialFields: prefs.defaultFields,
              style: prefs.style,
            );
      await Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => page),
      );
    } catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('无法准备导出：$error')),
      );
    }
  }

  void _showInfo(
    int index,
    DownloadPageLogic logic,
    BuildContext context, {
    DownloadedItem? itemOverride,
    ImageProvider<Object>? initialCoverProvider,
  }) {
    final item = itemOverride ?? logic.comics[index];
    if (CoverObservation.enabled) {
      CoverObservation.beginAction('download-sheet');
      // 关闭态连 detail 参数都不求值：保持"仅观察不改变任何行为"的严格口径。
      CoverObservation.record(
        'download-page',
        'sheet',
        detail: UiMode.m1(context) ? 'open-m1' : 'open-side',
        subject: CoverObservation.digest(item.id),
      );
    }
    if (UiMode.m1(context)) {
      final screenHeight = MediaQuery.of(context).size.height;
      final maxSize = screenHeight > 0
          ? math.min(0.8, math.max(0.5, (screenHeight - 92) / screenHeight))
          : 0.8;
      const minSize = 0.3;
      final sheetController = DraggableScrollableController();
      showModalBottomSheet(
        context: context,
        isScrollControlled: true,
        showDragHandle: false,
        useSafeArea: false,
        backgroundColor: Colors.transparent,
        builder: (context) {
          return DraggableScrollableSheet(
            controller: sheetController,
            initialChildSize: 0.6,
            minChildSize: minSize,
            maxChildSize: maxSize,
            expand: false,
            builder: (context, scrollController) {
              return Material(
                color: Theme.of(context).colorScheme.surface,
                surfaceTintColor: Theme.of(context).colorScheme.surfaceTint,
                shape: const RoundedRectangleBorder(
                  borderRadius: BorderRadius.vertical(
                    top: Radius.circular(16),
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: DownloadedComicInfoView._withInitialCoverProvider(
                  item,
                  logic,
                  scrollController: scrollController,
                  sheetController: sheetController,
                  sheetMaxSize: maxSize,
                  sheetMinSize: minSize,
                  initialCoverProvider: initialCoverProvider,
                ),
              );
            },
          );
        },
      ).whenComplete(() {
        if (CoverObservation.enabled) {
          CoverObservation.record(
            'download-page',
            'sheet',
            detail: 'close-m1',
            subject: CoverObservation.digest(item.id),
          );
        }
        sheetController.dispose();
      });
    } else {
      showSideBar(
        App.globalContext ?? context,
        DownloadedComicInfoView._withInitialCoverProvider(
          item,
          logic,
          initialCoverProvider: initialCoverProvider,
        ),
        useSurfaceTintColor: true,
      );
    }
  }

  /// 右下角悬浮按钮。
  ///
  /// 非多选态：单个「进入多选」FAB（原行为）。多选态：删除 FAB + 其上方同尺寸
  /// 「添加至本地收藏」FAB；两个 FAB 必须给不同的 `heroTag`，否则同屏 Hero 冲突。
  Widget _buildFAB(BuildContext context, DownloadPageLogic logic) {
    final deleteOrSelectFab = FloatingActionButton(
      heroTag: widget.location == null ? 'download-delete-fab' : null,
      enableFeedback: true,
      onPressed: logic.isDeleteOperationRunning
          ? null
          : () {
              if (!logic.selecting) {
                _locationFlashDelay.cancel();
                logic.selecting = true;
                logic.update();
              } else {
                if (logic.selectedNum == 0) return;
                showDialog(
                  context: context,
                  builder: (dialogContext) {
                    return AlertDialog(
                      title: Text(
                          buildDeleteActionTexts(count: logic.selectedNum)
                              .title
                              .tl),
                      content: Text(
                          buildDeleteActionTexts(count: logic.selectedNum)
                              .content
                              .tl),
                      actions: [
                        TextButton(
                          onPressed: () => App.globalBack(),
                          child: Text("取消".tl),
                        ),
                        TextButton(
                          onPressed: () async {
                            App.globalBack();
                            final items = <DownloadedItem>[];
                            for (int i = 0; i < logic.selected.length; i++) {
                              if (logic.selected[i] &&
                                  logic.canDeleteItem(logic.comics[i])) {
                                items.add(logic.comics[i]);
                              }
                            }
                            if (items.isEmpty) {
                              return;
                            }
                            final error = await logic.deleteItems(items);
                            if (error != null && context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text(error)),
                              );
                              return;
                            }
                          },
                          child: Text(
                              buildDeleteActionTexts(count: logic.selectedNum)
                                  .confirmLabel
                                  .tl),
                        ),
                      ],
                    );
                  },
                );
              }
            },
      child: logic.selecting
          ? const Icon(Icons.delete_forever_outlined)
          : const Icon(Icons.checklist_outlined),
    );
    if (!logic.selecting) {
      final session = widget.location;
      if (session == null ||
          session.length == 0 ||
          logic.searchMode ||
          logic._view == _DownloadedLibraryView.remote) {
        return deleteOrSelectFab;
      }
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SearchLocationNavigation(session: session),
          deleteOrSelectFab,
        ],
      );
    }
    final ids = _selectedDownloadIds(logic);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (ids.isNotEmpty) SearchLocationLauncher(downloadIds: ids),
        FloatingActionButton(
          key: const ValueKey('download-favorite-fab'),
          heroTag: 'download-favorite-fab',
          tooltip: '添加至本地收藏'.tl,
          onPressed: logic.isDeleteOperationRunning || logic.selectedNum == 0
              ? null
              : () => unawaited(_addToLocalFavoriteFolder(context, logic)),
          child: const Icon(Icons.bookmark_add_outlined),
        ),
        const SizedBox(height: 12),
        deleteOrSelectFab,
      ],
    );
  }

  Widget _buildTitle(BuildContext context, DownloadPageLogic logic) {
    if (logic.searchMode && !logic.selecting) {
      final focus = logic.searchInit;
      logic.searchInit = false;
      return LocalSearchField(
        controller: logic.searchController,
        autofocus: focus,
        hintText: "搜索".tl,
        showSearchIcon: false,
        showClearButton: true,
        onSuggestionTap: (suggestion) =>
            _applyDownloadSearchSuggestion(logic, suggestion),
      );
    } else {
      final defaultTitle = logic.pageTitle?.trim().isNotEmpty == true
          ? logic.pageTitle!.trim()
          : "已下载".tl;
      if (logic.selecting) {
        return Text(
          "已选择 @num 个项目".tlParams({"num": logic.selectedNum.toString()}),
        );
      }
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(defaultTitle),
          if (logic.shizukuRestricted) ...[
            const SizedBox(width: 8),
            const _PermissionRestrictedChip(),
          ],
        ],
      );
    }
  }

  /// 点击已下载页的建议条目：填词并立即按共享控制器规则过滤。
  ///
  /// 作者条目用 `authorClick` 模式：只做 artist 命名空间的别名反查（避免中文
  /// 作者名被当作通用标签反查变宽），由控制器按当前表计算；表晚到/替换时按
  /// 最新表重算并重放（不固化点击瞬间可能为空的别名）。
  /// 标签条目按 `appdata.localTagClickMode` 决定填译文还是原文，别名由控制器反查。
  void _applyDownloadSearchSuggestion(
    DownloadPageLogic logic,
    LocalSearchSuggestion suggestion,
  ) {
    final prefersRaw = appdata.localTagClickMode == 'raw';
    final query = suggestion.isAuthor
        ? suggestion.authorName
        : (prefersRaw ? suggestion.value : suggestion.preferredText);
    logic.searchController.setText(query);
    if (suggestion.isAuthor) {
      unawaited(
        logic.searchController.search(keyword: query, authorClick: true),
      );
      return;
    }
    unawaited(logic.searchController.search(keyword: query));
  }

  Widget _buildAppbar(BuildContext context, DownloadPageLogic logic) {
    return SliverAppbar(
      title: _buildTitle(context, logic),
      color: logic.selecting
          ? Theme.of(context).colorScheme.primaryContainer
          : null,
      leading: logic.selecting
          ? IconButton(
              // 与系统返回键共用 `exitSelection()`（见它的注释：三处一份写法）。
              onPressed: () => logic.exitSelection(),
              icon: const Icon(Icons.close),
            )
          : null,
      actions: _buildActions(context, logic),
    );
  }

  List<Widget> _buildActions(BuildContext context, DownloadPageLogic logic) {
    const panelTitle = '已下载 · 档位';
    // 档位项与面板宽度共用同一份列表：宽度按标签实测（见下方 `panelWidth`），
    // 标题也只写一处，避免面板标题与宽度算式各写一份文案而分叉。
    final viewEntries = <LibraryViewSelectorEntry<_DownloadedLibraryView>>[
      for (final view in _DownloadedLibraryView.values)
        LibraryViewSelectorEntry<_DownloadedLibraryView>(
          value: view,
          label: _downloadedLibraryViewLabel(view),
          icon: _downloadedLibraryViewIcon(view),
          enabled:
              view == _DownloadedLibraryView.local || logic.remoteAvailable,
          disabledReason: '远程服务不可用',
        ),
    ];
    return [
      // 档位（本地已下载 / 聚合 / 远程 · 已下载）——36 号从内容区顶部那行
      // `SegmentedButton` 挪到工具栏，改用与图集页同一套的圆角面板选择器
      // （`components/library_view_selector.dart`）。
      //
      // 显示条件沿用既有的 `showSourceSelector`（配了远程地址、且不是远程根子页面）；
      // 需要远程的两档在远程不可用时**置灰并写明原因**，而不是从面板里消失。
      if (logic.showSourceSelector)
        LibraryViewSelectorAction<_DownloadedLibraryView>(
          title: panelTitle,
          entries: viewEntries,
          selected: logic._view,
          onSelected: (view) => unawaited(logic._setView(view)),
          // 2026-11-30 用户真机反馈档位面板「宽过头」，此前固定默认 280。本页有
          // 「远程 · 已下载」这种长标签，不能套短档位版（上限 200 会折行），所以
          // 用公共算式的默认上限（280）：默认字号实测行宽 ≈ 218（真实中文字体，
          // 长标签 98 + 固定件 112 + 呼吸 8）/ 232（测试 Ahem 字体）；字号再大最多
          // 回到 280，不会比改动前更挤。
          panelWidth: libraryViewSelectorPanelWidthForLabels(
            context: context,
            title: panelTitle,
            labels: <String>[for (final entry in viewEntries) entry.label],
          ),
        ),
      if (logic.showManualRemoteRefreshButton)
        Tooltip(
          message: '刷新远程'.tl,
          child: IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: logic.triggerManualRemoteRefresh,
          ),
        ),
      if (!logic.selecting && !logic.searchMode)
        Tooltip(
          message: '下载队列'.tl,
          child: IconButton(
            icon: const Icon(Icons.downloading_outlined),
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const DownloadingPage()),
              );
            },
          ),
        ),
      if (!logic.selecting && !logic.searchMode)
        Tooltip(
          message: "排序".tl,
          child: IconButton(
            icon: const Icon(Icons.sort),
            onPressed: () async {
              bool changed = false;
              var sortMode = int.parse(appdata.settings[26][0]);
              var reverse = appdata.settings[26][1] == "1";
              await showDialog(
                context: context,
                builder: (context) => StatefulBuilder(
                  builder: (context, setDialogState) => SimpleDialog(
                    title: Text("漫画排序模式".tl),
                    children: [
                      SizedBox(
                        width: 400,
                        child: Column(
                          children: [
                            ListTile(
                              title: Text("漫画排序模式".tl),
                              trailing: DropdownButton<int>(
                                value: sortMode,
                                items: [
                                  DropdownMenuItem(
                                      value: 0, child: Text("时间".tl)),
                                  DropdownMenuItem(
                                      value: 1, child: Text("漫画名".tl)),
                                  DropdownMenuItem(
                                      value: 2, child: Text("作者名".tl)),
                                  DropdownMenuItem(
                                      value: 3, child: Text("大小".tl)),
                                ],
                                onChanged: (i) {
                                  if (i == null || i == sortMode) {
                                    return;
                                  }
                                  setDialogState(() {
                                    sortMode = i;
                                  });
                                  appdata.settings[26] = appdata.settings[26]
                                      .replaceRange(0, 1, i.toString());
                                  appdata.updateSettings();
                                  changed = true;
                                },
                              ),
                            ),
                            ListTile(
                              title: Text("倒序".tl),
                              trailing: Switch(
                                value: reverse,
                                onChanged: (b) {
                                  if (b == reverse) {
                                    return;
                                  }
                                  setDialogState(() {
                                    reverse = b;
                                  });
                                  appdata.settings[26] = appdata.settings[26]
                                      .replaceRange(1, 2, b ? "1" : "0");
                                  appdata.updateSettings();
                                  changed = true;
                                },
                              ),
                            ),
                            ListTile(
                              title: Text("显示数据库全部记录".tl),
                              subtitle: Text(
                                "包含本地已删除但数据库仍有记录的项".tl,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                              trailing: Switch(
                                value: appdata.settings[
                                        localLibraryShowAllDatabaseRecordsSettingIndex] ==
                                    '1',
                                onChanged: (b) {
                                  setDialogState(() {
                                    appdata.settings[
                                            localLibraryShowAllDatabaseRecordsSettingIndex] =
                                        b ? '1' : '0';
                                  });
                                  appdata.updateSettings();
                                  changed = true;
                                },
                              ),
                            ),
                          ],
                        ),
                      )
                    ],
                  ),
                ),
              );
              if (changed) {
                logic.refresh();
              }
            },
          ),
        ),
      // 多选态快捷收藏：紧挨 `...` 更多按钮，点击直接执行、不弹菜单。
      // 与搜索页 `local_search_page.dart` 的多选顶栏保持同一交互。
      if (logic.selecting)
        IconButton(
          key: const ValueKey('download-appbar-favorite'),
          tooltip: '添加至本地收藏'.tl,
          icon: const Icon(Icons.bookmark_add_outlined),
          onPressed: logic.isDeleteOperationRunning || logic.selectedNum == 0
              ? null
              : () => unawaited(_addToLocalFavoriteFolder(context, logic)),
        ),
      if (logic.selecting)
        Tooltip(
          message: "更多".tl,
          child: IconButton(
            icon: const Icon(Icons.more_horiz),
            onPressed: () {
              showMenu(
                context: context,
                position: RelativeRect.fromLTRB(
                  MediaQuery.of(context).size.width - 60,
                  50,
                  MediaQuery.of(context).size.width - 60,
                  50,
                ),
                items: [
                  PopupMenuItem(
                    height: kMinInteractiveDimension,
                    child: Text("全选".tl),
                    onTap: () {
                      for (int i = 0; i < logic.selected.length; i++) {
                        logic.selected[i] = true;
                      }
                      logic.selectedNum = logic.comics.length;
                      logic.update();
                    },
                  ),
                  PopupMenuItem(
                    height: kMinInteractiveDimension,
                    child: Text("导出".tl),
                    onTap: () => unawaited(
                      _exportSelected(context, logic),
                    ),
                  ),
                  PopupMenuItem(
                    height: kMinInteractiveDimension,
                    child: Text("导出清单".tl),
                    onTap: () => unawaited(
                      _exportSelectedManifest(context, logic),
                    ),
                  ),
                  PopupMenuItem(
                    child: Text("查看漫画详情".tl),
                    onTap: () => Future.delayed(
                      const Duration(milliseconds: 200),
                      () {
                        if (logic.selectedNum != 1) {
                          // showToast not available in picakeep
                        } else {
                          for (int i = 0; i < logic.selected.length; i++) {
                            if (logic.selected[i]) {
                              _toComicInfoPage(logic.comics[i]);
                            }
                          }
                        }
                      },
                    ),
                  ),
                  PopupMenuItem(
                    child: Text("添加至本地收藏".tl),
                    onTap: () => Future.delayed(
                      const Duration(milliseconds: 200),
                      () {
                        if (!context.mounted) return;
                        _addToLocalFavoriteFolder(context, logic);
                      },
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      if (!logic.selecting)
        Tooltip(
          message: "搜索".tl,
          child: IconButton(
            icon: const Icon(Icons.search),
            onPressed: logic.toggleSearchMode,
          ),
        )
    ];
  }

  Future<void> _exportSelected(
    BuildContext context,
    DownloadPageLogic logic,
  ) async {
    final items = <DownloadedItem>[];
    for (int i = 0; i < logic.selected.length; i++) {
      if (logic.selected[i]) items.add(logic.comics[i]);
    }
    if (items.isEmpty) return;
    await _exportItems(
      context,
      logic,
      items,
      includeContent: true,
    );
  }

  Future<void> _exportSelectedManifest(
    BuildContext context,
    DownloadPageLogic logic,
  ) async {
    final items = <DownloadedItem>[];
    for (int i = 0; i < logic.selected.length; i++) {
      if (logic.selected[i]) items.add(logic.comics[i]);
    }
    if (items.isEmpty) return;
    await _exportItems(
      context,
      logic,
      items,
      includeContent: false,
    );
  }

  Future<void> _addToLocalFavoriteFolder(
      BuildContext pageContext, DownloadPageLogic logic) async {
    if (!mounted ||
        !pageContext.mounted ||
        !identical(_logic, logic) ||
        !logic.selecting) {
      return;
    }
    final messenger = ScaffoldMessenger.of(pageContext);
    final selection = logic.selected;
    final selectionSnapshot = List<bool>.of(selection);
    final items = <FavoriteItem>[];
    final additions = <Map<String, dynamic>>[];
    try {
      for (var i = 0; i < selection.length; i++) {
        if (!selection[i]) continue;
        final comic = logic.comics[i];
        final item = FavoriteItem.fromDownloadedItem(comic,
            coverPath: logic.coverFor(comic).path);
        item.tags = List.unmodifiable(item.tags);
        if (item.target.isEmpty) throw StateError('漫画没有可用的收藏标识');
        items.add(item);
        additions.add(plazaEntryFromDownload(comic, favorite: item));
      }
      if (items.isEmpty) throw StateError('请先选择漫画');
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('无法添加到收藏：$e')));
      return;
    }
    LocalFolderCopyOutcome? outcome;
    final plaza = PlazaDestination(additions);
    try {
      outcome = await showLocalFolderCopySheet(
        pageContext,
        comics: List<FavoriteItem>.unmodifiable(items),
        verb: '添加',
        multiSelect: true,
        allowCreateFolder: true,
        title: '添加到本地收藏',
        plaza: plaza,
      );
    } catch (e) {
      if (mounted && pageContext.mounted) {
        messenger.showSnackBar(SnackBar(content: Text('无法添加到收藏：$e')));
      }
      return;
    }
    if (!mounted ||
        !pageContext.mounted ||
        !identical(_logic, logic) ||
        !identical(selection, logic.selected) ||
        !logic.selecting ||
        selection.length != selectionSnapshot.length ||
        Iterable<int>.generate(selection.length)
            .any((i) => selection[i] != selectionSnapshot[i])) {
      return;
    }
    if (plaza.confirmed) {
      logic.exitSelection();
      return;
    }
    if (outcome == null) return;
    if (outcome.allCompleted) {
      logic.selecting = false;
      logic.selectedNum = 0;
      for (var i = 0; i < logic.selected.length; i++) {
        logic.selected[i] = false;
      }
      logic.update();
    }
    if (context.mounted) {
      showLocalFolderCopyFeedback(context, outcome, verb: '添加');
    }
  }

  Widget _buildEmptyState(BuildContext context, DownloadPageLogic logic) {
    final path = logic.emptyStatePathText();
    final showRemoteDisconnectedHint = logic.showRemoteDisconnectedHint;
    final remoteAddress = logic.remoteServerAddressText;
    final hasLoadIssue = logic.hasLoadIssue;
    final title = showRemoteDisconnectedHint
        ? '远程服务当前未连接'.tl
        : (logic.loadIssueTitle ?? '暂无已下载的漫画'.tl);
    final detail = showRemoteDisconnectedHint
        ? (remoteAddress.isEmpty
            ? '已配置远程服务，但当前无法连接，请检查服务状态或地址配置。'.tl
            : '当前无法连接到 $remoteAddress，请检查服务是否在线。'.tl)
        : logic.loadIssueDetail;
    final actionLabel = showRemoteDisconnectedHint
        ? '刷新连接状态'.tl
        : hasLoadIssue
            ? '重新加载'.tl
            : '重新扫描磁盘'.tl;
    final hintText = showRemoteDisconnectedHint
        ? '如地址无误，请确认远程服务已启动且当前网络可达。'.tl
        : hasLoadIssue
            ? '可以点击重新加载再次尝试。'.tl
            : '请确保下载目录中存在 download.db 数据库文件。'.tl;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              showRemoteDisconnectedHint
                  ? Icons.cloud_off_outlined
                  : hasLoadIssue
                      ? (logic.loadIssueTimedOut
                          ? Icons.hourglass_disabled_outlined
                          : Icons.error_outline)
                      : Icons.download_done,
              size: 64,
              color: Colors.grey,
            ),
            const SizedBox(height: 16),
            Text(
              title,
              style: const TextStyle(fontSize: 18, color: Colors.grey),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            if (detail != null && detail.isNotEmpty)
              Text(
                detail,
                style: const TextStyle(fontSize: 12, color: Colors.grey),
                textAlign: TextAlign.center,
              )
            else if (path.isNotEmpty)
              Text(
                '下载目录: $path',
                style: const TextStyle(fontSize: 12, color: Colors.grey),
                textAlign: TextAlign.center,
              ),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: () async {
                if (showRemoteDisconnectedHint || hasLoadIssue) {
                  logic.refresh();
                  if (!context.mounted) {
                    return;
                  }
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('已重新开始加载'.tl)),
                  );
                  return;
                }
                final count = await logic.rescanDisk();
                if (!context.mounted) {
                  return;
                }
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('扫描完成，共发现 $count 个漫画'.tl)),
                );
              },
              icon: const Icon(Icons.refresh),
              label: Text(actionLabel),
            ),
            const SizedBox(height: 8),
            Text(
              hintText,
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.outline,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  // ignore: unused_element
  Widget _buildEmptyStateLegacy(BuildContext context, DownloadPageLogic logic) {
    final path = logic.emptyStatePathText();
    final showRemoteDisconnectedHint = logic.showRemoteDisconnectedHint;
    final remoteAddress = logic.remoteServerAddressText;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              showRemoteDisconnectedHint
                  ? Icons.cloud_off_outlined
                  : Icons.download_done,
              size: 64,
              color: Colors.grey,
            ),
            const SizedBox(height: 16),
            Text(
              showRemoteDisconnectedHint ? '远程服务当前未连接'.tl : '暂无已下载的漫画'.tl,
              style: const TextStyle(fontSize: 18, color: Colors.grey),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            if (showRemoteDisconnectedHint)
              Text(
                remoteAddress.isEmpty
                    ? '已配置远程服务，但当前无法连接，请检查服务状态或地址配置。'.tl
                    : '当前无法连接到 $remoteAddress，请检查服务是否在线。'.tl,
                style: const TextStyle(fontSize: 12, color: Colors.grey),
                textAlign: TextAlign.center,
              )
            else if (path.isNotEmpty)
              Text('下载目录: $path',
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                  textAlign: TextAlign.center),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: () async {
                final count = await logic.rescanDisk();
                if (!context.mounted) {
                  return;
                }
                if (showRemoteDisconnectedHint) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('已刷新远程连接状态'.tl)),
                  );
                } else {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('扫描完成，共发现 $count 个漫画')),
                  );
                }
              },
              icon: const Icon(Icons.refresh),
              label:
                  Text(showRemoteDisconnectedHint ? '刷新连接状态'.tl : '重新扫描磁盘'.tl),
            ),
            const SizedBox(height: 8),
            Text(
              showRemoteDisconnectedHint
                  ? '如地址无误，请确认远程服务已启动且当前网络可达。'.tl
                  : '请确保下载目录中存在 download.db 数据库文件'.tl,
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.outline,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}

const _previewTagHorizontalPadding = 8.0;
const _previewTagVerticalPadding = 4.0;
const _previewTagSpacing = 6.0;
const _previewTagRunSpacing = 6.0;
const _previewTagMaxWidth = 140.0;
const _previewTagTextStyle = TextStyle(fontSize: 12);

bool _previewTextOverflows({
  required String text,
  required TextStyle style,
  required double maxWidth,
  required TextScaler textScaler,
  required TextDirection textDirection,
  required Locale? locale,
  required int maxLines,
}) {
  if (text.trim().isEmpty || !maxWidth.isFinite || maxWidth <= 0) {
    return false;
  }
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: textDirection,
    textScaler: textScaler,
    locale: locale,
    maxLines: maxLines,
    ellipsis: '\u2026',
  )..layout(maxWidth: maxWidth);
  final overflowed = painter.didExceedMaxLines;
  painter.dispose();
  return overflowed;
}

List<String> _previewVisibleTagPrefix({
  required List<String> tags,
  required int maxRows,
  required double maxWidth,
  required TextStyle textStyle,
  required TextScaler textScaler,
  required TextDirection textDirection,
  required Locale? locale,
}) {
  if (tags.isEmpty || maxRows <= 0 || !maxWidth.isFinite || maxWidth <= 0) {
    return const <String>[];
  }

  final maxChipWidth = math.min(_previewTagMaxWidth, maxWidth);
  final maxTextWidth = math.max(
    1.0,
    maxChipWidth - _previewTagHorizontalPadding * 2,
  );
  final visible = <String>[];
  var row = 0;
  var rowWidth = 0.0;
  for (final tag in tags) {
    final painter = TextPainter(
      text: TextSpan(text: tag, style: textStyle),
      textDirection: textDirection,
      textScaler: textScaler,
      locale: locale,
      maxLines: 1,
      ellipsis: '\u2026',
    )..layout(maxWidth: maxTextWidth);
    final chipWidth = math.min(
      maxChipWidth,
      painter.width + _previewTagHorizontalPadding * 2,
    );
    painter.dispose();
    final nextWidth =
        rowWidth == 0 ? chipWidth : rowWidth + _previewTagSpacing + chipWidth;
    if (rowWidth > 0 && nextWidth > maxWidth) {
      row++;
      rowWidth = chipWidth;
    } else {
      rowWidth = nextWidth;
    }
    if (row >= maxRows) {
      break;
    }
    visible.add(tag);
  }
  return visible;
}

class DownloadedComicInfoView extends StatefulWidget {
  const DownloadedComicInfoView(
    this.item,
    this.logic, {
    super.key,
    this.scrollController,
    this.sheetController,
    this.sheetMaxSize,
    this.sheetMinSize = 0.3,
  })  : _initialCoverProvider = null,
        _usesDownloadedPageCoverIdentity = false;

  const DownloadedComicInfoView._withInitialCoverProvider(
    this.item,
    this.logic, {
    this.scrollController,
    this.sheetController,
    this.sheetMaxSize,
    this.sheetMinSize = 0.3,
    required ImageProvider<Object>? initialCoverProvider,
  })  : _initialCoverProvider = initialCoverProvider,
        _usesDownloadedPageCoverIdentity = true;

  final DownloadedItem item;
  final DownloadPageLogic? logic;
  final ScrollController? scrollController;
  final DraggableScrollableController? sheetController;
  final double? sheetMaxSize;
  final double sheetMinSize;
  final ImageProvider<Object>? _initialCoverProvider;
  final bool _usesDownloadedPageCoverIdentity;

  @override
  State<DownloadedComicInfoView> createState() =>
      _DownloadedComicInfoViewState();
}

class _DownloadedComicInfoViewState extends State<DownloadedComicInfoView> {
  String name = "";
  String author = "";
  String source = "";
  List<String> tags = const <String>[];
  List<String> eps = [];
  List<int> downloadedEps = [];

  bool get _isArchive {
    final comic = _comic;
    if (comic is LocalLibraryComicItem) {
      return comic.isArchiveItem;
    }
    if (comic is RemoteLibraryComicItem) {
      return comic.isArchive;
    }
    return false;
  }

  String get _chapterCountText {
    if (_isArchive) {
      return '${eps.length} ${eps.length == 1 ? '章' : '章节'}';
    }
    final completed = downloadedEps
        .where((index) => index >= 0 && index < eps.length)
        .toSet()
        .length;
    return '已下载 $completed / 共 ${eps.length} 章节';
  }

  bool get _canToggleChapterNumber {
    final comic = _comic;
    if (comic is LocalLibraryComicItem) {
      return comic.isArchiveItem ||
          (comic.sourceDisplayName == '合集图集' && comic.eps.length > 1);
    }
    if (comic is RemoteLibraryComicItem) {
      return comic.isArchive ||
          (comic.isCustomLibraryRoot && comic.hasMultipleEpisodes);
    }
    return false;
  }

  bool get _isCollectionShellAlbum {
    final comic = _comic;
    if (comic is LocalLibraryComicItem) {
      return comic.sourceDisplayName == '合集图集';
    }
    if (comic is RemoteLibraryComicItem) {
      return comic.metadataSourceDisplayName.trim() == '合集图集';
    }
    return false;
  }

  String _stripCollectionShellPrefix(String title) {
    if (!_isCollectionShellAlbum) {
      return title;
    }
    final itemTitle = _comic.name.trim();
    final normalizedTitle = title.trim();
    if (itemTitle.isEmpty || !normalizedTitle.startsWith(itemTitle)) {
      return title;
    }
    final rest = normalizedTitle.substring(itemTitle.length).trimLeft();
    final cleaned =
        rest.replaceFirst(RegExp(r'^[\s/_\\\-—:：]+'), '').trimLeft();
    return cleaned.isEmpty ? title : cleaned;
  }

  String _chapterNumberDisplayName({
    required int index,
    required int episodeIndex,
    required String title,
  }) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) {
      return '${episodeIndex > 0 ? episodeIndex : index + 1}';
    }
    if (RegExp(r'^(第\s*)?\d+\s*(章|话|集|回)?([\s._-]+|$)').hasMatch(trimmed)) {
      return trimmed;
    }
    return '${episodeIndex > 0 ? episodeIndex : index + 1} $trimmed';
  }

  List<String> get _displayNames {
    final comic = _comic;
    if (comic is LocalLibraryComicItem && comic.isArchiveItem) {
      return LocalLibraryManager.archiveDisplayChapterNames(comic);
    }
    if (comic is LocalLibraryComicItem && comic.sourceDisplayName == '合集图集') {
      final titles = eps
          .map((title) => _stripCollectionShellPrefix(title))
          .toList(growable: false);
      if (!readArchiveUseChapterNumber()) {
        return titles;
      }
      return List<String>.generate(titles.length, (index) {
        return _chapterNumberDisplayName(
          index: index,
          episodeIndex: index + 1,
          title: titles[index],
        );
      });
    }
    if (comic is RemoteLibraryComicItem) {
      final titles = eps
          .map((title) => _stripCollectionShellPrefix(title))
          .toList(growable: false);
      if (!comic.isArchive && !comic.isCustomLibraryRoot) {
        return titles;
      }
      if (!readArchiveUseChapterNumber()) {
        return titles;
      }
      return List<String>.generate(titles.length, (index) {
        final episodeIndex = index < comic.episodesData.length
            ? comic.episodesData[index].index
            : index + 1;
        return _chapterNumberDisplayName(
          index: index,
          episodeIndex: episodeIndex,
          title: titles[index],
        );
      });
    }
    return eps;
  }

  ScrollController? _ownedScrollController;
  ScrollController get _scrollController =>
      widget.scrollController ?? _ownedScrollController!;
  late DownloadedItem _comic;
  String? _resolvedCoverPath;
  bool _loadingRemoteDetail = false;
  bool _authorExpanded = false;
  bool _tagsExpanded = false;

  @override
  void initState() {
    super.initState();
    if (widget.scrollController == null) {
      _ownedScrollController = ScrollController();
    }
    _comic = widget.item;
    _syncInfo();
    _resolveCoverIfNeeded();
    _loadRemoteDetailIfNeeded();
  }

  @override
  void dispose() {
    _ownedScrollController?.dispose();
    super.dispose();
  }

  Future<void> _loadRemoteDetailIfNeeded() async {
    final comic = _comic;
    if (comic is! RemoteLibraryComicItem) {
      return;
    }
    if (comic.hasUsableDetailPayload) {
      return;
    }
    setState(() {
      _loadingRemoteDetail = true;
    });
    try {
      final detail = await comic.client.fetchItemDetail(comic.id);
      if (!mounted) {
        return;
      }
      setState(() {
        _comic = detail;
        _syncInfo();
        _authorExpanded = false;
        _tagsExpanded = false;
      });
      _resolveCoverIfNeeded();
    } catch (_) {
      if (!mounted) {
        return;
      }
    } finally {
      if (mounted) {
        setState(() {
          _loadingRemoteDetail = false;
        });
      }
    }
  }

  void deleteEpisode(int i) {
    if (widget.logic == null || !widget.logic!.canDeleteItem(_comic)) {
      return;
    }
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text("确认删除".tl),
        content: Text("要删除这个章节吗".tl),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text("取消".tl),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(ctx);
              final message = await DownloadManager().deleteEpisode(_comic, i);
              if (message == null && mounted) {
                setState(_syncInfo);
              } else if (message != null && mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(message)),
                );
              }
            },
            child: Text("确认".tl),
          ),
        ],
      ),
    );
  }

  void _handleSheetWheel(PointerSignalEvent event) {
    final sheet = widget.sheetController;
    if (sheet == null || !sheet.isAttached) return;
    if (event is! PointerScrollEvent) return;
    final dy = event.scrollDelta.dy;
    if (dy <= 0) return;
    final maxSize = widget.sheetMaxSize ?? 1.0;
    if (sheet.size >= maxSize - 0.0001) return;
    final screenHeight = MediaQuery.of(context).size.height;
    if (screenHeight <= 0) return;
    final next = (sheet.size + dy / screenHeight).clamp(
      widget.sheetMinSize,
      maxSize,
    );
    sheet.jumpTo(next);
  }

  Widget _buildHeader(ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildCover(theme),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  style: theme.textTheme.titleLarge,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                if (author.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  _buildAuthorSection(theme),
                ],
                if (source.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          source,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.outline,
                          ),
                        ),
                      ),
                      if (_comic
                          case LocalLibraryComicItem(
                            canForgetArchivePassword: true
                          )) ...[
                        const SizedBox(width: 6),
                        IconButton(
                          onPressed: _forgetArchivePassword,
                          icon: const Icon(Icons.lock_reset),
                          iconSize: 18,
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 28,
                            minHeight: 28,
                          ),
                          tooltip: '忘记密码'.tl,
                          color: theme.colorScheme.primary,
                        ),
                      ],
                    ],
                  ),
                ],
                const SizedBox(height: 8),
                Text(
                  _chapterCountText,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.outline,
                  ),
                ),
                if (tags.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _buildTagsSection(theme),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAuthorSection(ThemeData theme) {
    final style = theme.textTheme.bodyMedium ?? const TextStyle();
    return LayoutBuilder(
      builder: (context, constraints) {
        final overflow = _previewTextOverflows(
          text: author,
          style: style,
          maxWidth: constraints.maxWidth,
          textScaler: MediaQuery.textScalerOf(context),
          textDirection: Directionality.of(context),
          locale: Localizations.maybeLocaleOf(context),
          maxLines: 2,
        );
        final expanded = overflow && _authorExpanded;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              author,
              style: style,
              maxLines: expanded ? null : 2,
              overflow: expanded ? TextOverflow.visible : TextOverflow.ellipsis,
            ),
            if (overflow)
              _buildDisclosureChip(
                key: const ValueKey('downloaded-preview-author-disclosure'),
                theme: theme,
                expanded: expanded,
                label: (expanded ? '收起作者' : '展开作者').tl,
                onTap: () => setState(() {
                  _authorExpanded = !expanded;
                }),
              ),
          ],
        );
      },
    );
  }

  Widget _buildTagsSection(ThemeData theme) {
    final translatedTags = tags
        .map(translatePrefixedTagLabel)
        .map((tag) => tag.trim())
        .where((tag) => tag.isNotEmpty)
        .toList(growable: false);
    if (translatedTags.isEmpty) {
      return const SizedBox.shrink();
    }
    final textStyle =
        DefaultTextStyle.of(context).style.merge(_previewTagTextStyle);
    return LayoutBuilder(
      builder: (context, constraints) {
        final visibleTags = _previewVisibleTagPrefix(
          tags: translatedTags,
          maxRows: 2,
          maxWidth: constraints.maxWidth,
          textStyle: textStyle,
          textScaler: MediaQuery.textScalerOf(context),
          textDirection: Directionality.of(context),
          locale: Localizations.maybeLocaleOf(context),
        );
        final overflow = visibleTags.length < translatedTags.length;
        final displayTags = _tagsExpanded ? translatedTags : visibleTags;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: _previewTagSpacing,
              runSpacing: _previewTagRunSpacing,
              children: [
                for (final tag in displayTags) _buildPreviewTag(theme, tag),
              ],
            ),
            if (overflow)
              _buildDisclosureChip(
                key: const ValueKey('downloaded-preview-tags-disclosure'),
                theme: theme,
                expanded: _tagsExpanded,
                label: (_tagsExpanded ? '收起标签' : '展开标签').tl,
                onTap: () => setState(() {
                  _tagsExpanded = !_tagsExpanded;
                }),
              ),
          ],
        );
      },
    );
  }

  Widget _buildPreviewTag(ThemeData theme, String tag) {
    return Container(
      constraints: const BoxConstraints(maxWidth: _previewTagMaxWidth),
      padding: const EdgeInsets.symmetric(
        horizontal: _previewTagHorizontalPadding,
        vertical: _previewTagVerticalPadding,
      ),
      decoration: BoxDecoration(
        color: theme.colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        tag,
        style: _previewTagTextStyle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  Widget _buildDisclosureChip({
    required Key key,
    required ThemeData theme,
    required bool expanded,
    required String label,
    required VoidCallback onTap,
  }) {
    final colorScheme = theme.colorScheme;
    return Semantics(
      key: key,
      button: true,
      expanded: expanded,
      label: label,
      child: SizedBox(
        height: 44,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(999),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: _previewTagHorizontalPadding,
                  vertical: _previewTagVerticalPadding,
                ),
                decoration: BoxDecoration(
                  color: colorScheme.tertiaryContainer,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  label,
                  style: _previewTagTextStyle.copyWith(
                    color: colorScheme.onTertiaryContainer,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildChapterTitleRow(ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Row(
        children: [
          Text('章节'.tl, style: theme.textTheme.titleMedium),
          const Spacer(),
          if (_canToggleChapterNumber) ...[
            Text('序号', style: theme.textTheme.bodySmall),
            Transform.scale(
              scale: 0.8,
              child: Switch(
                value: readArchiveUseChapterNumber(),
                onChanged: (v) async {
                  await writeArchiveUseChapterNumber(v);
                  setState(() {});
                },
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildChapterGrid(ThemeData theme) {
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      sliver: SliverGrid(
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 300,
          childAspectRatio: 4,
        ),
        delegate: SliverChildBuilderDelegate(
          (BuildContext context, int i) {
            final isDownloaded = _isArchive || downloadedEps.contains(i);
            final displayNames = _displayNames;
            return Padding(
              padding: const EdgeInsets.all(4),
              child: InkWell(
                borderRadius: const BorderRadius.all(Radius.circular(16)),
                onTap: () => readSpecifiedEps(i),
                onLongPress: () => deleteEpisode(i),
                onSecondaryTapDown: (_) => deleteEpisode(i),
                child: Material(
                  color: isDownloaded
                      ? theme.colorScheme.primaryContainer
                      : theme.colorScheme.surfaceContainerHighest,
                  surfaceTintColor: theme.colorScheme.surfaceTint,
                  borderRadius: const BorderRadius.all(Radius.circular(16)),
                  child: Row(
                    children: [
                      const SizedBox(width: 16),
                      Expanded(
                        child: Text(
                          i < displayNames.length ? displayNames[i] : eps[i],
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 4),
                      if (!_isArchive && isDownloaded)
                        const Icon(Icons.download_done_outlined),
                      const SizedBox(width: 16),
                    ],
                  ),
                ),
              ),
            );
          },
          childCount: eps.length,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mediaQuery = MediaQuery.of(context);
    final topSpacer =
        widget.scrollController != null ? 12.0 : mediaQuery.padding.top + 12.0;
    Widget content = CustomScrollView(
      controller: _scrollController,
      slivers: [
        SliverToBoxAdapter(child: SizedBox(height: topSpacer)),
        SliverToBoxAdapter(child: _buildHeader(theme)),
        if (_loadingRemoteDetail)
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: LinearProgressIndicator(minHeight: 2),
            ),
          ),
        SliverToBoxAdapter(child: _buildChapterTitleRow(theme)),
        _buildChapterGrid(theme),
      ],
    );
    if (widget.sheetController != null) {
      content = Listener(
        onPointerSignal: _handleSheetWheel,
        child: content,
      );
    }
    return SafeArea(
      top: false,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: content),
          Padding(
            padding: EdgeInsets.fromLTRB(
              16,
              12,
              16,
              math.max(mediaQuery.padding.bottom, 16),
            ),
            child: SizedBox(
              height: 56,
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton.tonal(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(56),
                      ),
                      onPressed: () {
                        Navigator.of(context).pop();
                        _toComicInfoPage(_comic);
                      },
                      child: Text("查看详情".tl),
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(56),
                      ),
                      onPressed: read,
                      child: Text("阅读".tl),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _resolveCoverIfNeeded() async {
    final comic = _comic;
    if (comic is! LocalLibraryComicItem) {
      return;
    }
    final cached = comic.localCoverPath?.trim();
    if (cached != null && cached.isNotEmpty) {
      if (_resolvedCoverPath != cached && mounted) {
        setState(() {
          _resolvedCoverPath = cached;
        });
      } else {
        _resolvedCoverPath = cached;
      }
      return;
    }
    final path = await LocalLibraryManager().resolveCoverPathForItem(comic);
    if (!mounted) {
      return;
    }
    final resolved = path?.trim();
    if (resolved == null ||
        resolved.isEmpty ||
        _resolvedCoverPath == resolved) {
      return;
    }
    setState(() {
      _resolvedCoverPath = resolved;
    });
  }

  Widget _buildCover(ThemeData theme) {
    // 底栏/侧栏面板封面。本地项一律走 privileged-aware provider，而非裸 Image.file：
    // root/shizuku 模式无 MANAGE_EXTERNAL_STORAGE，Image.file(File(path)) 读外部路径
    // 会静默失败破图——这正是「底栏/侧栏封面只有这两个权限下不显示」的根因。
    // 下载页私有入口的 managed 项固定使用逻辑 provider，避免解析路径后到时换源；
    // 公共构造及其他调用者保持原 provider 路径。
    final resolvedCoverPath = _resolvedCoverPath?.trim();
    final comic = _comic;
    ImageProvider<Object>? coverProvider;
    if (comic is LocalLibraryComicItem && comic.isManagedDownloadItem) {
      final logic = widget.logic;
      coverProvider = !widget._usesDownloadedPageCoverIdentity || logic == null
          ? LocalLibraryManager().coverImageProviderForItem(comic)
          : logic.coverImageProviderFor(comic);
    } else if (resolvedCoverPath != null && resolvedCoverPath.isNotEmpty) {
      coverProvider =
          LocalLibraryManager().imageProviderForLocalPath(resolvedCoverPath);
    } else if (comic is LocalLibraryComicItem) {
      coverProvider = LocalLibraryManager().coverImageProviderForItem(comic);
    } else {
      coverProvider = widget.logic?.coverImageProviderFor(comic) ??
          (comic is RemoteLibraryComicItem ? comic.coverImageProvider : null);
    }

    final file = widget.logic?.coverFor(comic) ?? File('');
    final hasFile = file.path.trim().isNotEmpty;
    final keepManagedCover = widget._usesDownloadedPageCoverIdentity &&
        comic is LocalLibraryComicItem &&
        comic.isManagedDownloadItem &&
        coverProvider != null;
    final sourceProvider =
        keepManagedCover ? _unwrapCoverDisplayProvider(coverProvider) : null;
    final initialProvider = widget._initialCoverProvider;
    final displayProvider = sourceProvider != null &&
            initialProvider != null &&
            _unwrapCoverDisplayProvider(initialProvider) == sourceProvider
        ? initialProvider
        : coverProvider;
    return ClipRRect(
      borderRadius: const BorderRadius.all(Radius.circular(16)),
      child: Container(
        width: 92,
        height: 124,
        color: theme.colorScheme.surfaceContainerHighest,
        child: coverProvider != null
            ? Image(
                // ValueKey 依据逻辑源 provider：仅 display key 变化可 gapless；源键不变的手动清理不保证换键。
                key: sourceProvider == null ? null : ValueKey(sourceProvider),
                image: displayProvider!,
                fit: BoxFit.cover,
                gaplessPlayback: sourceProvider != null,
                errorBuilder: (_, __, ___) => _buildCoverPlaceholder(theme),
              )
            : hasFile
                ? Image.file(
                    file,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => _buildCoverPlaceholder(theme),
                  )
                : _buildCoverPlaceholder(theme),
      ),
    );
  }

  Widget _buildCoverPlaceholder(ThemeData theme) {
    return Center(
      child: Icon(
        Icons.menu_book_outlined,
        color: theme.colorScheme.outline,
        size: 32,
      ),
    );
  }

  void _syncInfo() {
    name = _comic.name;
    author = _downloadedItemAuthor(_comic);
    // 详情头与列表卡片必须同一口径：带上本页缓存的 venera 标记，
    // 否则同一本「覆盖但缺标签」的漫画在列表里写 `-缺`、点进去却没有。
    source = _downloadedItemSource(_comic, widget.logic?._veneraMarks);
    tags = _downloadedItemTags(_comic);
    eps = _comic.eps;
    downloadedEps = _comic.downloadedEps;
    if (_comic is RemoteLibraryComicItem &&
        downloadedEps.isEmpty &&
        eps.isNotEmpty) {
      downloadedEps =
          List<int>.generate(eps.length, (index) => index, growable: false);
    }
  }

  Future<void> read() async {
    var comic = _comic;
    if (comic is RemoteLibraryComicItem) {
      final unlocked = await _ensureRemoteArchiveUnlockedFor(context, comic);
      if (unlocked == null) {
        return;
      }
      comic = unlocked;
    }
    if (!mounted) {
      return;
    }
    await comic.read(context: context);
    if (mounted) {
      setState(_syncInfo);
    }
  }

  Future<void> readSpecifiedEps(int i) async {
    var comic = _comic;
    if (comic is RemoteLibraryComicItem) {
      final unlocked = await _ensureRemoteArchiveUnlockedFor(context, comic);
      if (unlocked == null) {
        return;
      }
      comic = unlocked;
    }
    if (!mounted) {
      return;
    }
    await comic.read(ep: i + 1, context: context);
    if (mounted) {
      setState(_syncInfo);
    }
  }

  Future<void> _forgetArchivePassword() async {
    final comic = _comic;
    if (comic is! LocalLibraryComicItem || !comic.canForgetArchivePassword) {
      return;
    }
    final confirmed = await confirmForgetArchivePassword(context);
    if (!confirmed ||
        !mounted ||
        !identical(comic, _comic) ||
        !comic.canForgetArchivePassword) {
      return;
    }
    final path = comic.fileSystemPath ?? '';
    if (path.isEmpty) return;
    ArchivePasswordStore.instance.forget(path);
    comic.markArchiveLocked();
    App.notifyLocalDataChanged();
    if (mounted) Navigator.of(context).maybePop();
  }
}

class _PermissionRestrictedChip extends StatelessWidget {
  const _PermissionRestrictedChip();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: cs.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        '权限受限',
        style: TextStyle(
          fontSize: 11,
          color: cs.onErrorContainer,
        ),
      ),
    );
  }
}
