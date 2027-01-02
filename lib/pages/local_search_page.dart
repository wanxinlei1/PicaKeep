import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/comic_selection_frame.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/layout.dart';
import 'package:picakeep/components/local_search/local_search_controller.dart';
import 'package:picakeep/components/local_search/local_search_selection.dart';
import 'package:picakeep/components/local_search/local_search_field.dart';
import 'package:picakeep/components/local_search/local_search_suggestion.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_export/download_export.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_search_cover.dart';
import 'package:picakeep/foundation/local_search_data_source.dart';
import 'package:picakeep/foundation/pixiv_detail_session.dart';
import 'package:picakeep/foundation/pixiv_local_detail.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/trash.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/pages/online_comic/pixiv_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/pixiv_detail_pager.dart';
import 'package:picakeep/pages/online_common/batch_download_entry_resolver.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';

import 'package:picakeep/tools/tags_translation.dart';
import 'package:picakeep/tools/translations.dart';
import 'search_location.dart' show SearchLocationLauncher;
import 'favorites/favorite_export_adapter.dart';
import 'favorites/local_favorites.dart';
import 'local_comic_detail_page.dart';
import 'favorites/local_folder_copy_sheet.dart';
import 'package:picakeep/pages/share_plaza/plaza_destination.dart';
import 'package:picakeep/pages/share_plaza/plaza_entry.dart';

export 'package:picakeep/foundation/local_search_data_source.dart'
    show LocalSearchType;

class LocalSearchPage extends StatefulWidget {
  const LocalSearchPage({
    this.searchType = LocalSearchType.all,
    this.initialKeyword = '',
    this.dataSource = const LocalSearchDataSource(),
    this.coverResolver,
    this.favoriteFolder,
    super.key,
  });

  final LocalSearchType searchType;
  final String initialKeyword;
  final LocalSearchDataSource dataSource;
  final LocalSearchCoverResolver? coverResolver;

  /// 单夹搜索的目标收藏夹名（124 §124.3）。
  ///
  /// 非 null（收藏夹展开时点搜索）：只搜这个夹——数据源过滤 + 页面侧结果过滤，
  /// 范围固定为「收藏」、不显示范围切换；null（未进夹的顶部全局搜索）保持
  /// 原行为，仍搜全部收藏。
  final String? favoriteFolder;

  @override
  State<LocalSearchPage> createState() => _LocalSearchPageState();
}

class _LocalSearchPageState extends State<LocalSearchPage> {
  late final LocalSearchController _searchController;
  TextEditingController get _controller => _searchController.textController;
  List<LocalSearchResult> _results = [];
  late LocalSearchType _scope;
  int _searchRevision = 0;
  int _chipsRevision = 0;
  String? _searchError;
  bool _editing = true;
  bool _hasSearched = false;
  bool _isSearching = false;

  /// 多选态：与已下载页同一套状态命名与语义。
  ///
  /// `selected` 与 `_results` 按下标一一对应（不是 id 集合）：搜索结果刷新时
  /// 必须调用 [_resetSelected] 重建同长列表，否则旧下标会越界或错选。
  bool _selecting = false;
  int _selectedNum = 0;
  List<bool> _selected = <bool>[];
  bool _isDeleting = false;
  late final LocalSearchCoverResolver _covers;

  @override
  void initState() {
    super.initState();
    _searchController = LocalSearchController(
      triggerMode: LocalSearchTriggerMode.submit,
      smartMatchEnabled: () => appdata.localSearchSmartMatch,
    )..onSearch = _performSearch;
    _covers = widget.coverResolver ?? LocalSearchCoverResolver();
    App.localDataVersion.addListener(_onCoverSourcesChanged);
    App.serviceConfigVersion.addListener(_onCoverSourcesChanged);
    App.serviceRuntimeVersion.addListener(_onCoverSourcesChanged);
    _scope = widget.favoriteFolder != null
        ? LocalSearchType.favoritesOnly
        : widget.searchType;
    _loadChips();
    tagTranslationChanges.addListener(_onTagTableChanged);
    // 懒加载中文标签翻译表（对齐在线搜索页 _tagsReady 模式）；
    // 加载失败时静默保持 false，不影响英文直配与热门回退
    loadTagTranslations().then((_) {
      if (!mounted) return;
      _searchController.setTagTranslationsReady(
        true,
        recomputeSuggestions: _editing,
      );
    }).catchError((_) {});
    // 繁体表用于「繁体译名反查」（tags_tw.json 约 1.26MB）：不阻塞首帧，
    // 就绪后由 _onTagTableChanged 重放上次搜索。
    unawaited(loadTagTranslationsTW().catchError((_) {}));
    final initialKeyword = widget.initialKeyword.trim();
    if (initialKeyword.isNotEmpty) {
      _searchController.setText(initialKeyword);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_searchController.search(keyword: initialKeyword));
        }
      });
    }
  }

  @override
  void dispose() {
    tagTranslationChanges.removeListener(_onTagTableChanged);
    App.localDataVersion.removeListener(_onCoverSourcesChanged);
    App.serviceConfigVersion.removeListener(_onCoverSourcesChanged);
    App.serviceRuntimeVersion.removeListener(_onCoverSourcesChanged);
    _covers.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _onCoverSourcesChanged() {
    // 定位目标页可能覆盖在当前搜索页上方；多选期间保留结果快照与勾选，
    // 避免底层数据/服务广播清空多选并卸载定位会话。
    if (!mounted ||
        _selecting ||
        _editing ||
        _searchController.lastSubmittedKeyword == null) {
      return;
    }
    unawaited(_searchController.replayLastSearch());
  }

  /// 搜索结果整体换批（搜索 / 切 scope / 清空）时重建选中位置。
  ///
  /// 与已下载页 `resetSelected` 同义：保留「按下标存」的语义，长度必须与
  /// `_results` 一致；调用点全部在 `setState` 内，不单独触发重建。
  void _resetSelected(int count) {
    _selected = List<bool>.filled(count, false);
    _selectedNum = 0;
    _selecting = false;
  }

  /// 退出多选：清空选择并恢复搜索栏（对齐已下载页 exitSelection）。
  void _exitSelection() {
    if (!_selecting && _selectedNum == 0 && _selected.every((v) => !v)) {
      return;
    }
    setState(() {
      _selecting = false;
      _selectedNum = 0;
      for (var i = 0; i < _selected.length; i++) {
        _selected[i] = false;
      }
    });
  }

  /// 长按 / 桌面右键进入多选并选中该项。
  void _enterSelection(int index) {
    if (index < 0 || index >= _results.length) return;
    FocusScope.of(context).unfocus();
    setState(() {
      if (_selected.length != _results.length) {
        _selected = List<bool>.filled(_results.length, false);
      }
      _selecting = true;
      if (!_selected[index]) {
        _selected[index] = true;
        _selectedNum++;
      }
      _selectedNum = _selected.where((v) => v).length;
    });
  }

  /// 多选态点击：切换该项；最后一项取消后自动退出多选（同已下载页）。
  void _toggleSelection(int index) {
    if (index < 0 || index >= _results.length) return;
    setState(() {
      if (_selected.length != _results.length) {
        _selected = List<bool>.filled(_results.length, false);
      }
      _selected[index] = !_selected[index];
      _selectedNum = _selected.where((v) => v).length;
      if (_selectedNum == 0) {
        _selecting = false;
      }
    });
  }

  void _handleResultTap(int index, VoidCallback open) {
    if (_selecting) {
      _toggleSelection(index);
      return;
    }
    open();
  }

  void _handleResultLongPress(int index) {
    if (_selecting) return;
    _enterSelection(index);
  }

  /// 桌面右键与长按同义：进入多选并选中该条；多选态右键也切换。
  void _handleResultSecondaryTap(int index) {
    if (_selecting) {
      _toggleSelection(index);
      return;
    }
    _enterSelection(index);
  }

  LocalSearchSelectionActions get _selectionActions =>
      LocalSearchSelectionActions.fromSelection(
        results: _results,
        selected: _selected,
      );

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  /// 标签表（简体 / 繁体）就绪或替换后：重画列表标签，并把上次搜索按当前表重放。
  ///
  /// 为什么必须重放：用户直接回车时别名是「表就绪时现算」的；TW 表晚到后，
  /// 上次算出的别名不含繁体命中，只 setState 会留下「搜不到」的旧结果。
  /// 重放语义（见 `LocalSearchController.replayLastSearch`）：
  /// - 普通搜索：null 表示自动推导，重放按当前表重算 `tagAliasesForTag`；
  /// - 作者点击：保留 authorClick 模式，重放按当前表重算 `authorAliasesForName`
  ///   （表未就绪时点击算出的空别名不会被固化）；
  /// - 显式别名入参：保持原始列表（底层契约）。
  ///
  /// 为什么**不**再用 `_hasSearched` 门控：`initialKeyword` 冷启动时首查可能还在
  /// 途（`_hasSearched == false`），此时 CN/TW 大表就绪的广播若被丢弃不会再补发，
  /// 用户用中文/繁体关键词进页仍有搜不到的风险。在途时重放是安全的：`_performSearch`
  /// 用 `_searchRevision` 取消旧请求，旧响应回来后会被丢弃。
  void _onTagTableChanged() {
    if (!mounted) return;
    // 表可能先于 `loadTagTranslations().then` 就绪（notifier 在置 ready 后同步
    // 广播）；先同步控制器标记，避免重放时按“表未就绪”算出空别名。
    _searchController.setTagTranslationsReady(
      _searchController.tagTranslationsReady || tagTranslationsReady,
      recomputeSuggestions: _editing,
    );
    setState(() {});
    // 定位页可能盖在搜索结果上。别名表晚到时仍更新提示，但不重排已勾选
    // 的结果；下一次提交查询会按新表重新匹配。
    if (_selecting || _editing || _searchController.lastSubmittedKeyword == null) {
      return;
    }
    unawaited(_searchController.replayLastSearch());
  }

  Future<void> _loadChips() async {
    final revision = ++_chipsRevision;
    try {
      final chips = await _effectiveDataSource.collectChips(_scope);
      if (!mounted || revision != _chipsRevision) return;
      _searchController.setChips(chips, recomputeSuggestions: _editing);
    } catch (_) {
      // Suggestions are optional; a failed suggestion read must not block search.
      if (!mounted || revision != _chipsRevision) return;
      _searchController.markChipsUnavailable(recomputeSuggestions: _editing);
    }
  }

  void _changeScope(LocalSearchType scope) {
    // 单夹搜索固定范围（收藏）：不允许切到「已下载 / 全部」绕开当前夹。
    if (widget.favoriteFolder != null || _scope == scope) return;
    // 与提交时的 lastSubmittedKeyword 对齐：输入框可能仍是带引号的原始串。
    final query = _searchController.normalizedKeyword;
    final sameAsLast = query == _searchController.lastSubmittedKeyword;
    final aliases = sameAsLast
        ? _searchController.lastSubmittedAliases
        : const <String>[];
    // 上次是作者点击时，切 scope 也保留「仅 artist 别名」语义（重放按最新表
    // 重算），不能退化成显式旧列表或通用标签反查。
    final keepAuthorClick = sameAsLast && _searchController.lastWasAuthorClick;
    ++_searchRevision;
    _covers.cancelPending();
    setState(() {
      _scope = scope;
      _results = [];
      _searchError = null;
      _hasSearched = false;
      _isSearching = false;
      _editing = query.isEmpty;
      _resetSelected(0);
    });
    _searchController.clearChips();
    _loadChips();
    if (query.isNotEmpty) {
      unawaited(
        _searchController.search(
          keyword: query,
          aliases: keepAuthorClick ? null : aliases,
          authorClick: keepAuthorClick,
        ),
      );
    }
  }

  void _onSearchTextChanged(String value) {
    // Editing or clearing a query also invalidates any in-flight search.
    // 建议刷新由 LocalSearchField/控制器负责，这里只重置结果态。
    ++_searchRevision;
    _covers.cancelPending();
    setState(() {
      _editing = true;
      _results = [];
      _hasSearched = false;
      _isSearching = false;
      _searchError = null;
      _resetSelected(0);
    });
  }

  /// 执行搜索（由 [LocalSearchController] 在关键词/别名确定后回调）。
  ///
  /// 别名规则（自动反查、作者 artist 别名、智能匹配拆分）已收敛到控制器与
  /// `tags_translation.dart`；这里只负责页面状态机与数据源调用，并用
  /// `_searchRevision` 丢弃过期响应。
  Future<void> _performSearch(LocalSearchQuery query) async {
    final normalizedKeyword = query.keyword;
    final revision = ++_searchRevision;
    _covers.cancelPending();
    if (normalizedKeyword.isEmpty) {
      _onSearchTextChanged('');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _editing = false;
      _searchError = null;
      _isSearching = true;
    });
    try {
      final rawResults = await _effectiveDataSource.search(
        normalizedKeyword,
        _scope,
        aliases: query.aliases,
      );
      final results = _filterResultsByFavoriteFolder(rawResults);
      if (!mounted || revision != _searchRevision) return;
      setState(() {
        _results = results;
        _hasSearched = true;
        _isSearching = false;
        _resetSelected(results.length);
      });
    } catch (_) {
      if (!mounted || revision != _searchRevision) return;
      setState(() {
        _results = [];
        _searchError = '读取本地内容失败，请重试';
        _isSearching = false;
        _resetSelected(0);
      });
    }
  }

  /// 本次搜索实际使用的数据源。
  ///
  /// 单夹搜索时，把默认的 `LocalSearchDataSource` 换成带 `favoriteFolder` 的
  /// 实例，让查询在数据层就只扫当前夹（联想 chips 同理）；调用方注入的测试
  /// 子类保持原样（不丢 mock 行为），页面再用 [_filterResultsByFavoriteFolder]
  /// 按结果所属夹过滤一遍。
  LocalSearchDataSource get _effectiveDataSource {
    final folder = widget.favoriteFolder;
    if (folder == null) return widget.dataSource;
    if (widget.dataSource.favoriteFolder == folder) return widget.dataSource;
    if (widget.dataSource.runtimeType == LocalSearchDataSource) {
      return LocalSearchDataSource(favoriteFolder: folder);
    }
    return widget.dataSource;
  }

  /// 单夹搜索的结果过滤：结果必须属于当前收藏夹。
  ///
  /// 默认数据源已在查询时过滤；这里兜住注入数据源（测试 mock / 自定义数据源）
  /// 与未来其它来源的结果，保证「在『xxx』中搜索」真的只出现该夹的条目。
  List<LocalSearchResult> _filterResultsByFavoriteFolder(
    List<LocalSearchResult> results,
  ) {
    final folder = widget.favoriteFolder;
    if (folder == null) return results;
    return <LocalSearchResult>[
      for (final result in results)
        if (result.favoriteItem?.folder == folder) result,
    ];
  }

  String _formatSize(double? size) {
    if (size == null) return '未知大小'.tl;
    if (size > 1024) return '${(size / 1024).toStringAsFixed(1)}GB';
    return '${size.toStringAsFixed(1)}MB';
  }

  /// 列表标签的展示适配（注入点翻译：渲染层 `ComicTagChip` 保持纯展示）。
  ///
  /// 门控与本地详情页一致：只在 EH/NH 源 + 中文环境翻译，其它来源逐字原样——
  /// 否则 JM/Picacg 自带的中文标签会被二次处理（071 已论证的边界）。
  /// 不修改数据层 `tags` 原始值；不翻译时直接返回入参列表。
  List<String> _displayTags(List<String> tags, DownloadType source) {
    if (tags.isEmpty ||
        !shouldTranslateLocalDetailTags(
          source,
          Localizations.localeOf(context).languageCode,
        )) {
      return tags;
    }
    return <String>[
      for (final tag in tags) translatePrefixedTagLabel(tag),
    ];
  }

  /// 收藏条目类型是 [FavoriteType]（非下载枚举）；只有 EH/NH 需要标签翻译，
  /// 其余统一映射为 `other`，交给 [_displayTags] 的门控排除。
  DownloadType _downloadTypeForFavorite(FavoriteType type) {
    if (type == FavoriteType.ehentai) return DownloadType.ehentai;
    if (type == FavoriteType.nhentai) return DownloadType.nhentai;
    return DownloadType.other;
  }

  Widget _buildGridTile(LocalSearchResult result, int index) {
    final selected = index >= 0 && index < _selected.length && _selected[index];
    if (result.downloadItem != null) {
      final item = result.downloadItem!;
      return ComicSelectionFrame(
        key: ValueKey(('download', item.id, item.fileSystemPath)),
        frameKey: ValueKey('local-search-selection-$index'),
        selected: selected,
        radius: kComicSelectionFrameRadius,
        child: DownloadedComicTile(
          name: item.name,
          author: localSearchAuthor(item),
          imagePath: File(''),
          imageProvider: _covers.providerFor(result),
          optimizeCoverDecode: true,
          type: result.sourceLabel,
          tag: _displayTags(item.tags, item.type),
          onTap: () => _handleResultTap(index, () => _openResult(result)),
          size: _formatSize(item.comicSize),
          onLongTap: () => _handleResultLongPress(index),
          onSecondaryTap: (_) => _handleResultSecondaryTap(index),
        ),
      );
    }

    if (result.favoriteItem != null) {
      final favorite = result.favoriteItem!;
      final comic = favorite.comic;
      final localItem = result.localItem;
      return ComicSelectionFrame(
        key: ValueKey((
          'favorite',
          comic.type.key,
          comic.target,
          localItem?.id,
          localItem?.fileSystemPath
        )),
        frameKey: ValueKey('local-search-selection-$index'),
        selected: selected,
        radius: kComicSelectionFrameRadius,
        child: DownloadedComicTile(
          name: comic.name,
          author: comic.author,
          imagePath: File(''),
          imageProvider: _covers.providerFor(result),
          optimizeCoverDecode: true,
          type: result.sourceLabel,
          tag: _displayTags(
            comic.tags,
            _downloadTypeForFavorite(comic.type),
          ),
          onTap: () => _handleResultTap(index, () {
            if (localItem != null) {
              _openResult(result);
              return;
            }
            if (comic.type == FavoriteType.pixiv) {
              _openResult(result);
              return;
            }
            App.pushInner(
                () => LocalFavoritesFolder(folderName: favorite.folder));
          }),
          size: localItem != null ? _formatSize(localItem.comicSize) : '未下载'.tl,
          onLongTap: () => _handleResultLongPress(index),
          onSecondaryTap: (_) => _handleResultSecondaryTap(index),
        ),
      );
    }

    return const SizedBox.shrink();
  }

  Future<void> _openResult(LocalSearchResult result) async {
    final item = result.downloadItem ?? result.localItem;
    final target = result.favoriteItem?.comic;
    if (item != null && PixivLocalIdentity.fromItem(item) == null) {
      App.pushInner(() => LocalComicDetailPage(comic: item));
      return;
    }
    String keyFor(LocalSearchResult value) {
      final local = value.downloadItem ?? value.localItem;
      return local != null
          ? pixivLocalDetailKey(local)
          : 'favorite:${value.favoriteItem!.folder}:${value.favoriteItem!.comic.target}';
    }

    if (item == null &&
        (target == null ||
            target.type != FavoriteType.pixiv ||
            resolveOnlineTargetSpec(target.target, target.type) == null)) {
      return;
    }
    PixivDetailEntry? entryFor(LocalSearchResult value) {
      final local = value.downloadItem ?? value.localItem;
      if (local != null) {
        final identity = PixivLocalIdentity.fromItem(local);
        if (identity == null) return null;
        return PixivDetailEntry(
          key: keyFor(value),
          comicId: identity.workId ?? local.id,
          localFavoriteFolder: value.favoriteItem?.folder,
          builder: (_) => LocalComicDetailPage(comic: local),
        );
      }
      final favorite = value.favoriteItem;
      if (favorite == null || favorite.comic.type != FavoriteType.pixiv) {
        return null;
      }
      final spec =
          resolveOnlineTargetSpec(favorite.comic.target, FavoriteType.pixiv);
      if (spec == null) return null;
      return PixivDetailEntry(
        key: keyFor(value),
        comicId: spec.id,
        localFavoriteFolder: favorite.folder,
        builder: (_) => PixivComicPageV2(spec.id),
      );
    }

    final session = PixivDetailSession(
      scope: PixivDetailScope.localSearch,
      entries: _results.map(entryFor).whereType<PixivDetailEntry>(),
    );
    try {
      await App.pushInner(
          () => PixivDetailPager(session: session, initialKey: keyFor(result)));
    } finally {
      session.dispose();
    }
  }

  /// 点击建议条目。
  ///
  /// 作者条目去掉 `作者: ` 前缀后立即搜索；作者点击只做 artist 命名空间的别名
  /// 反查（避免中文作者名被当作通用标签反查变宽），由控制器按当前表计算
  /// （如 `长濑彻` / `長瀬 徹` ↔ `nagase tooru`）；表晚到/替换时重放会按最新表
  /// 重算，不固化点击瞬间可能为空的别名。
  /// 标签条目按设置 `appdata.localTagClickMode` 决定填入中文译文（默认）还是英文
  /// 原文，再由控制器按当前语言自动反查另一语言别名，保证跨语言命中。
  void _applySuggestion(LocalSearchSuggestion suggestion) {
    final prefersRaw = appdata.localTagClickMode == 'raw';
    final query = suggestion.isAuthor
        ? suggestion.authorName
        : (prefersRaw ? suggestion.value : suggestion.preferredText);
    _searchController.setText(query);
    if (suggestion.isAuthor) {
      // 作者点击只做 artist 命名空间的别名反查（避免中文作者名被当作通用标签
      // 反查变宽）；控制器用 authorClick 模式按当前表计算，并在表晚到时重放
      // 按最新表重算（不固化点击瞬间可能为空的别名）。
      // 旧契约「作者名没有翻译层，显式传空别名」已由 45 号 §14 推翻。
      unawaited(_searchController.search(keyword: query, authorClick: true));
      return;
    }
    // 不显式传 aliases：传 null 才会让控制器按中文输入自动反查英文 key；
    // 传空列表会抑制反查，中文译文就搜不到了。
    unawaited(_searchController.search(keyword: query));
  }

  List<Widget> _buildSelectionActions(BuildContext context) {
    final actions = _selectionActions;
    return [
      IconButton(
        key: const ValueKey('local-search-appbar-favorite'),
        tooltip: '添加至本地收藏'.tl,
        icon: const Icon(Icons.bookmark_add_outlined),
        onPressed: actions.canAddToLocalFavorites && !_isDeleting
            ? () => unawaited(_addSelectedToLocalFavorites())
            : null,
      ),
      Tooltip(
        message: '更多'.tl,
        child: IconButton(
          key: const ValueKey('local-search-selection-more'),
          icon: const Icon(Icons.more_horiz),
          onPressed: _isDeleting ? null : () => _showSelectionMenu(context),
        ),
      ),
    ];
  }

  /// 多选态 `...` 菜单：按计划 §4 第 9 条表分派可用性。
  ///
  /// `enabled: false` 的项仍显示（用户能看到「为什么没有」），但不可触发：
  /// 纯已下载的「批量下载」、纯收藏的「添加至本地收藏」都走这里置灰。
  void _showSelectionMenu(BuildContext context) {
    final actions = _selectionActions;
    showMenu<void>(
      context: context,
      position: RelativeRect.fromLTRB(
        MediaQuery.of(context).size.width - 60,
        50,
        MediaQuery.of(context).size.width - 60,
        50,
      ),
      items: [
        PopupMenuItem<void>(
          key: const ValueKey('local-search-menu-select-all'),
          height: kMinInteractiveDimension,
          onTap: _selectAll,
          child: Text('全选'.tl),
        ),
        PopupMenuItem<void>(
          key: const ValueKey('local-search-menu-export'),
          height: kMinInteractiveDimension,
          enabled: actions.canExport,
          onTap: () => unawaited(_exportSelection(includeContent: true)),
          child: Text('导出'.tl),
        ),
        PopupMenuItem<void>(
          key: const ValueKey('local-search-menu-export-manifest'),
          height: kMinInteractiveDimension,
          enabled: actions.canExportManifest,
          onTap: () => unawaited(_exportSelection(includeContent: false)),
          child: Text('导出清单'.tl),
        ),
        PopupMenuItem<void>(
          key: const ValueKey('local-search-menu-view-detail'),
          height: kMinInteractiveDimension,
          enabled: actions.canViewDetail,
          onTap: _viewSelectedDetail,
          child: Text('查看漫画详情'.tl),
        ),
        PopupMenuItem<void>(
          key: const ValueKey('local-search-menu-batch-download'),
          height: kMinInteractiveDimension,
          enabled: actions.canBatchDownload,
          onTap: () => unawaited(_batchDownloadSelected()),
          child: Text('批量下载'.tl),
        ),
        PopupMenuItem<void>(
          key: const ValueKey('local-search-menu-add-favorite'),
          height: kMinInteractiveDimension,
          enabled: actions.canAddToLocalFavorites,
          onTap: () => Future<void>.delayed(
            const Duration(milliseconds: 200),
            () => _addSelectedToLocalFavorites(),
          ),
          child: Text('添加至本地收藏'.tl),
        ),
        PopupMenuItem<void>(
          key: const ValueKey('local-search-menu-share-plaza'),
          height: kMinInteractiveDimension,
          enabled: actions.selected.isNotEmpty,
          onTap: () => Future<void>.delayed(
            const Duration(milliseconds: 200),
            () => _shareSelectedToPlaza(),
          ),
          child: Text('分享到广场'.tl),
        ),
      ],
    );
  }

  void _selectAll() {
    if (_results.isEmpty) return;
    setState(() {
      _selected = List<bool>.filled(_results.length, true);
      _selectedNum = _results.length;
      _selecting = true;
    });
  }

  /// 右下角两个 FAB：删除在下、收藏在上，均只在多选态显示。
  ///
  /// `heroTag` 必须不同（已下载页同款要求）：两个 FAB 同屏出现时默认 tag
  /// 会触发 Hero 冲突。
  Widget? _buildSelectionFabs() {
    if (!_selecting) return null;
    final actions = _selectionActions;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (actions.selected.isNotEmpty && !_isDeleting)
          SearchLocationLauncher(
            results: actions.selected,
            favoriteFolder: widget.favoriteFolder,
          ),
        FloatingActionButton(
          key: const ValueKey('local-search-favorite-fab'),
          heroTag: 'local-search-favorite-fab',
          tooltip: '添加至本地收藏'.tl,
          onPressed: actions.canAddToLocalFavorites && !_isDeleting
              ? () => unawaited(_addSelectedToLocalFavorites())
              : null,
          child: const Icon(Icons.bookmark_add_outlined),
        ),
        const SizedBox(height: 12),
        FloatingActionButton(
          key: const ValueKey('local-search-delete-fab'),
          heroTag: 'local-search-delete-fab',
          tooltip: '删除'.tl,
          onPressed: actions.canDelete && !_isDeleting
              ? () => unawaited(_confirmDeleteSelected())
              : null,
          child: _isDeleting
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2.4),
                )
              : const Icon(Icons.delete_forever_outlined),
        ),
      ],
    );
  }

  bool _canDeleteDownloadedCopy(DownloadedItem item) {
    if (item is LocalLibraryComicItem) {
      return item.canDelete &&
          (item.fileSystemPath?.trim().isNotEmpty ?? false);
    }
    return item.canDelete;
  }

  Future<void> _confirmDeleteSelected() async {
    final targets = <DownloadedItem>[
      for (final item in _selectionActions.downloadedCopies)
        if (_canDeleteDownloadedCopy(item)) item,
    ];
    if (targets.isEmpty) {
      _showMessage('选中的条目没有可删除的本地内容'.tl);
      return;
    }
    final texts = buildDeleteActionTexts(count: targets.length);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(texts.title.tl),
        content: Text(texts.content.tl),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text('取消'.tl),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(texts.confirmLabel.tl),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _isDeleting = true);
    App.beginNavigationLock();
    App.temporaryDisablePopGesture = true;
    String? error;
    try {
      for (final item in targets) {
        final result = await TrashManager.instance.deleteItem(item);
        if (!result.ok) {
          error = deleteFailureMessage(result.error).tl;
          break;
        }
      }
    } catch (e) {
      error = e.toString();
    } finally {
      App.temporaryDisablePopGesture = false;
      App.endNavigationLock();
    }
    if (!mounted) return;
    setState(() => _isDeleting = false);
    if (error != null) {
      _showMessage(error);
    }
    _exitSelection();
    unawaited(_searchController.replayLastSearch());
  }

  /// 添加至本地收藏：只处理下载结果（纯收藏 / 混合时的收藏子集不参与）。
  Future<void> _addSelectedToLocalFavorites() async {
    final selection = _selectionActions;
    final targets = selection.downloadsForFavorite;
    if (targets.isEmpty) {
      _showMessage('仅已下载的漫画可以添加到本地收藏'.tl);
      return;
    }
    final items = <FavoriteItem>[];
    try {
      for (final comic in targets) {
        final item = FavoriteItem.fromDownloadedItem(
          comic,
          coverPath: await _favoriteCoverPathFor(comic),
        );
        item.tags = List.unmodifiable(item.tags);
        if (item.target.isEmpty) throw StateError('漫画没有可用的收藏标识');
        items.add(item);
      }
    } catch (e) {
      _showMessage('无法添加到收藏：$e');
      return;
    }
    if (!mounted) return;
    LocalFolderCopyOutcome? outcome;
    try {
      outcome = await showLocalFolderCopySheet(
        context,
        comics: List<FavoriteItem>.unmodifiable(items),
        verb: '添加',
        multiSelect: true,
        allowCreateFolder: true,
        title: '添加到本地收藏',
        plaza: PlazaDestination([
          for (final result in selection.selected)
            if (result.favoriteItem != null)
              plazaEntryFromFavorite(result.favoriteItem!.comic)
            else if (result.downloadItem != null)
              plazaEntryFromDownload(result.downloadItem!),
        ]),
      );
    } catch (e) {
      if (mounted) _showMessage('无法添加到收藏：$e');
      return;
    }
    if (!mounted || outcome == null) return;
    if (outcome.allCompleted) {
      _exitSelection();
    }
    if (mounted) {
      showLocalFolderCopyFeedback(context, outcome, verb: '添加');
    }
  }

  /// 分享到广场：直接落在两档选择器的「分享到广场」档（保留左侧收藏入口与 canAddToLocalFavorites）。
  Future<void> _shareSelectedToPlaza() async {
    final selected = _selectionActions.selected;
    if (selected.isEmpty || !mounted) return;
    final entries = [
      for (final result in selected)
        if (result.favoriteItem != null)
          plazaEntryFromFavorite(result.favoriteItem!.comic)
        else if (result.downloadItem != null)
          plazaEntryFromDownload(result.downloadItem!)
        else if (result.localItem != null)
          plazaEntryFromDownload(result.localItem!),
    ];
    if (entries.isEmpty) return;
    final plaza = PlazaDestination(entries);
    if (!_selectionActions.canAddToLocalFavorites) {
      await showPlazaDraftPicker(context, plaza);
      if (mounted && plaza.confirmed) _exitSelection();
      return;
    }
    final items = <FavoriteItem>[];
    try {
      for (final result in selected) {
        if (result.favoriteItem != null) {
          items.add(result.favoriteItem!.comic);
        } else if (result.downloadItem != null) {
          final cover = await _favoriteCoverPathFor(result.downloadItem!);
          items.add(FavoriteItem.fromDownloadedItem(result.downloadItem!,
              coverPath: cover));
        }
      }
    } catch (_) {
      items.clear();
    }
    if (!mounted) return;
    final outcome = await showLocalFolderCopySheet(
      context,
      comics: List<FavoriteItem>.unmodifiable(items),
      verb: '添加',
      multiSelect: true,
      allowCreateFolder: true,
      title: '添加到本地收藏',
      initialSharing: true,
      plaza: plaza,
    );
    if (!mounted) return;
    if (plaza.confirmed) {
      _exitSelection();
      return;
    }
    if (outcome == null) return;
    if (outcome.allCompleted) _exitSelection();
    showLocalFolderCopyFeedback(context, outcome, verb: '添加');
  }

  /// 收藏卡片封面的 best-effort 路径：managed 本地源用惰性解析，旧下载用
  /// DownloadManager 的封面文件。解析失败不阻断收藏（留空由收藏页兜底）。
  Future<String> _favoriteCoverPathFor(DownloadedItem item) async {
    if (item is LocalLibraryComicItem) {
      final cached = item.localCoverPath?.trim();
      if (cached != null &&
          cached.isNotEmpty &&
          cached != LocalLibraryManager.noCoverSentinel) {
        return cached;
      }
      try {
        return await LocalLibraryManager().resolveCoverPathForItem(item) ?? '';
      } catch (_) {
        return '';
      }
    }
    final localPath = item.localCoverPath?.trim();
    if (localPath != null && localPath.isNotEmpty) return localPath;
    return DownloadManager().getCover(item.id).path;
  }

  String _downloadPathFor(DownloadedItem item) {
    final fsPath = item.fileSystemPath?.trim();
    if (fsPath != null && fsPath.isNotEmpty) return fsPath;
    return '${DownloadManager().path}/${item.directory ?? ''}';
  }

  Future<void> _exportSelection({required bool includeContent}) async {
    final selected = _selectionActions.selected;
    if (selected.isEmpty) return;
    final requests = <DownloadExportRequest>[];
    try {
      for (final result in selected) {
        final download = result.downloadItem ?? result.localItem;
        if (download != null) {
          requests.add(await DownloadExportRequestFactory.fromItem(
            download,
            fallbackPath: _downloadPathFor(download),
            translateTag: translatePrefixedTagLabel,
          ));
          continue;
        }
        final favorite = result.favoriteItem;
        if (favorite != null) {
          requests.addAll(await buildLocalFavoriteExportRequests(
            [favorite.comic],
            translateTag: translatePrefixedTagLabel,
          ));
        }
      }
    } catch (error) {
      _showMessage('无法准备导出：$error');
      return;
    }
    if (!mounted) return;
    if (requests.isEmpty) {
      _showMessage('没有可导出的条目'.tl);
      return;
    }
    final prefs = await readDownloadExportPreferences();
    if (!mounted) return;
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
  }

  /// 查看漫画详情：仅单条可用（多选时菜单项已置灰）。
  void _viewSelectedDetail() {
    final selected = _selectionActions.selected;
    if (selected.length != 1) return;
    final result = selected.single;
    final favorite = result.favoriteItem;
    if (favorite != null &&
        result.downloadItem == null &&
        result.localItem == null) {
      unawaited(OpenFavoriteComicHelper.open(favorite.comic));
      return;
    }
    unawaited(_openResult(result));
  }

  String? _sourceKeyForFavoriteType(FavoriteType type) {
    if (type == FavoriteType.picacg) return 'picacg';
    if (type == FavoriteType.ehentai) return 'ehentai';
    if (type == FavoriteType.jm) return 'jm';
    if (type == FavoriteType.nhentai) return 'nhentai';
    if (type == FavoriteType.pixiv) return 'pixiv';
    if (isSameFavoriteSource(type, FavoriteType.komiic)) return 'Komiic';
    return null;
  }

  /// 批量下载只处理「收藏且尚无本地副本」的条目；混合选择中的已下载项跳过。
  Future<void> _batchDownloadSelected() async {
    final targets = _selectionActions.downloadableFavorites;
    if (targets.isEmpty) return;
    final messenger = ScaffoldMessenger.of(context);
    var queued = 0;
    final failures = <String>[];
    for (final result in targets) {
      if (!mounted || !_selecting) return;
      final comic = result.favoriteItem!.comic;
      try {
        // JS 收藏前置分流：`resolveOnlineTargetSpec` 对 JS 先返回 null，不能只靠
        // `_sourceKeyForFavoriteType`。JS 目标复用同一套在线 JS 计划（与在线搜索/
        // 探索/网络收藏/本地收藏夹内容页同一条 `_chapterPlan` 链），其余来源走原路径。
        final jsTarget = resolveJsFavoriteBatchTarget(comic);
        final ComicSource source;
        final String targetId;
        if (jsTarget != null) {
          final jsSource = ComicSource.find(jsTarget.sourceKey);
          if (jsSource == null) {
            failures.add('${comic.name}：JS 源未安装或已移除');
            continue;
          }
          if (!jsSource.isEnabled) {
            failures.add('${comic.name}：JS 源已停用，请先在来源设置里启用');
            continue;
          }
          source = jsSource;
          targetId = jsTarget.comicId;
        } else {
          final spec = resolveOnlineTargetSpec(comic.target, comic.type);
          final sourceKey = _sourceKeyForFavoriteType(comic.type);
          final builtInSource =
              sourceKey == null ? null : ComicSource.find(sourceKey);
          if (spec == null || builtInSource == null) {
            failures.add('${comic.name}：该来源暂不支持批量下载');
            continue;
          }
          if (!builtInSource.isEnabled) {
            failures.add('${comic.name}：来源已停用');
            continue;
          }
          source = builtInSource;
          targetId = spec.id;
        }
        final key = '${comic.type.key}:${comic.target}';
        final plan = await prepareOnlineBatchDownloadPlan(
          source: source,
          comic: CustomComic(
            comic.name,
            comic.author,
            comic.coverPath,
            targetId,
            comic.tags,
            '',
            source.key,
          ),
          key: key,
          isCurrent: () => mounted && _selecting,
        );
        if (plan == null) continue;
        if (!mounted) return;
        final entry = await plan.selectForEnqueue(
          context,
          () => mounted && _selecting,
        );
        if (entry == null) continue;
        final enqueueResult = await entry.enqueue();
        if (enqueueResult.error) {
          failures
              .add('${comic.name}：${enqueueResult.errorMessageWithoutNull}');
        } else if (enqueueResult.dataOrNull == true) {
          queued++;
        }
      } catch (error) {
        failures.add('${comic.name}：$error');
      }
    }
    if (!mounted) return;
    final message = failures.isEmpty
        ? '已加入下载队列 $queued 本'.tl
        : '已加入 $queued 本，${failures.length} 本失败：${failures.first}'.tl;
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  Widget _buildScopeSelector() {
    final colors = Theme.of(context).colorScheme;
    final favoriteFolder = widget.favoriteFolder;
    if (favoriteFolder != null) {
      // 单夹搜索：范围固定为当前收藏夹，不显示「收藏/已下载/全部」切换，
      // 只给出明确提示，让用户知道搜的不是全部收藏。
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
        child: Material(
          color: colors.surfaceContainerLow,
          borderRadius: BorderRadius.circular(20),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            child: Row(
              children: [
                Icon(Icons.folder_outlined, size: 20, color: colors.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '在「$favoriteFolder」中搜索'.tl,
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      child: Material(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(20),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final scope in LocalSearchType.values)
                    ChoiceChip(
                      key: ValueKey('local-search-scope-${scope.name}'),
                      avatar: Icon(
                          switch (scope) {
                            LocalSearchType.favoritesOnly =>
                              Icons.bookmarks_outlined,
                            LocalSearchType.downloadsOnly =>
                              Icons.download_done_rounded,
                            LocalSearchType.all => Icons.layers_outlined,
                          },
                          size: 18),
                      label: Text(switch (scope) {
                        LocalSearchType.favoritesOnly => '收藏',
                        LocalSearchType.downloadsOnly => '已下载',
                        LocalSearchType.all => '全部',
                      }),
                      selected: _scope == scope,
                      onSelected:
                          _selecting ? null : (_) => _changeScope(scope),
                      showCheckmark: false,
                      materialTapTargetSize: MaterialTapTargetSize.padded,
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                switch (_scope) {
                  LocalSearchType.favoritesOnly => '搜索所有本地收藏夹中的作品',
                  LocalSearchType.downloadsOnly => '搜索本地已下载与导入的作品',
                  LocalSearchType.all => '合并搜索本地收藏与已下载，重复作品只显示一次',
                },
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSearchError() => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_searchError!, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              FilledButton.tonalIcon(
                onPressed: () =>
                    unawaited(_searchController.replayLastSearch()),
                icon: const Icon(Icons.refresh),
                label: const Text('重试'),
              ),
            ],
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final page = Scaffold(
      floatingActionButton: _buildSelectionFabs(),
      appBar: AppBar(
        leading: _selecting
            ? IconButton(
                key: const ValueKey('local-search-selection-close'),
                tooltip: '退出多选'.tl,
                icon: const Icon(Icons.close),
                onPressed: _exitSelection,
              )
            : null,
        title: _selecting
            ? Text(
                '已选择 @num 个项目'.tlParams({'num': _selectedNum.toString()}),
              )
            : LocalSearchField(
                controller: _searchController,
                autofocus:
                    widget.initialKeyword.trim().isEmpty && !_hasSearched,
                hintText: widget.favoriteFolder != null
                    ? '搜索当前收藏夹'.tl
                    : switch (_scope) {
                        LocalSearchType.favoritesOnly => '搜索收藏',
                        LocalSearchType.downloadsOnly => '搜索已下载',
                        LocalSearchType.all => '搜索本地内容',
                      },
                onChanged: _onSearchTextChanged,
                onSuggestionTap: _applySuggestion,
              ),
        actions: _selecting
            ? _buildSelectionActions(context)
            : [
                if (_controller.text.isNotEmpty)
                  IconButton(
                    tooltip: '清空搜索',
                    icon: const Icon(Icons.clear),
                    onPressed: () {
                      _controller.clear();
                      _searchController.clearSuggestions();
                      _onSearchTextChanged('');
                    },
                  ),
              ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildScopeSelector(),
          Expanded(
            child: _isSearching
                ? const Center(child: CircularProgressIndicator())
                : _searchError != null
                    ? _buildSearchError()
                    : !_hasSearched
                        ? Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.search,
                                  size: 64,
                                  color: Theme.of(context).colorScheme.outline,
                                ),
                                const SizedBox(height: 16),
                                Text(
                                  widget.favoriteFolder != null
                                      ? '输入关键词搜索「${widget.favoriteFolder}」'
                                      : _scope == LocalSearchType.favoritesOnly
                                          ? '输入关键词搜索收藏夹漫画'
                                          : _scope ==
                                                  LocalSearchType.downloadsOnly
                                              ? '输入关键词搜索本地已下载漫画'
                                              : '输入关键词搜索本地收藏和下载',
                                  style: TextStyle(
                                    color:
                                        Theme.of(context).colorScheme.outline,
                                  ),
                                ),
                              ],
                            ),
                          )
                        : _results.isEmpty
                            ? const Center(child: Text('未找到匹配的漫画'))
                            : CoverMotionPageHost(
                                itemScopeKey: Object.hash(
                                  _scope,
                                  Object.hashAll(_results.map(
                                    (result) =>
                                        result.downloadItem?.id ??
                                        result.localItem?.id ??
                                        result.favoriteItem?.comic.target ??
                                        result.title,
                                  )),
                                ),
                                child: GridView.builder(
                                  key: ValueKey(
                                      'local-search-results-${_scope.name}'),
                                  padding:
                                      const EdgeInsets.symmetric(horizontal: 4),
                                  gridDelegate: SliverGridDelegateWithComics(),
                                  itemCount: _results.length,
                                  itemBuilder: (ctx, i) =>
                                      _buildGridTile(_results[i], i),
                                ),
                              ),
          ),
        ],
      ),
    );
    // 返回键优先级与已下载页一致：多选中先退出多选，不 pop 页面。
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_selecting) _exitSelection();
      },
      child: page,
    );
  }
}
