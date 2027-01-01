/// 编辑器「添加作品」独立选择页。
///
/// 结构参照真实「已下载 / 收藏」页：
/// * 默认落在「已下载」列表（只展示自己的本地下载；不带原页标题与下载图标）；
/// * 右下悬浮着类似插画页的来源组件：展开可选「已下载 / 收藏 / 清单」，每项带
///   已选数量角标；收起时组件自身显示两类来源已选总数；
/// * 「收藏」只保留工具栏（新建 / 搜索 / 更新信息 / 档位，无排序）、收藏夹
///   分栏 tabs 与收藏夹网格；点「搜索」展开搜索收藏夹；点收藏夹进入其内容
///   列表（可再搜作品，无排序）；
/// * 「清单」打开底部抽屉，只列当前已选条目，可逐项移除；
/// * 无论编辑的是谁的清单，候选都来自当前用户自己的本地下载 / 本地收藏；
///   已在当前清单里的条目标「已加入」不可选，选中只并入当前清单。
///
/// 预览的数据仍是本地 mock：本地已下载来自 [PlazaLocalLibraryStore] 的演示
/// keys，本地收藏为 `source == '本地收藏'` 的样例；收藏夹按样目现算。
library;

import 'package:flutter/material.dart';

import '../local_library_store.dart';
import '../models.dart';
import '../tokens.dart';
import '../widgets/cover_art.dart';
import '../widgets/editor_models.dart';
import '../widgets/plaza_feedback.dart';
import '../widgets/share_item_tile.dart';

enum EditorPickSource { downloaded, localFavorites }

extension EditorPickSourceX on EditorPickSource {
  String get label => switch (this) {
        EditorPickSource.downloaded => '已下载',
        EditorPickSource.localFavorites => '收藏',
      };

  IconData get icon => switch (this) {
        EditorPickSource.downloaded => Icons.download_done_rounded,
        EditorPickSource.localFavorites => Icons.bookmark_rounded,
      };
}

/// 当前来源可选的条目（预览用本地快照；顺序沿用候选顺序）。
List<ShareItem> editorPickCandidatesFor(EditorPickSource source) {
  final Iterable<ShareItem> all = editorSampleCandidates();
  return switch (source) {
    EditorPickSource.downloaded => <ShareItem>[
        for (final ShareItem item in all)
          if (PlazaLocalLibraryStore.instance.isLocallyDownloaded(item)) item,
      ],
    EditorPickSource.localFavorites => <ShareItem>[
        for (final ShareItem item in all)
          if (item.source == '本地收藏') item,
      ],
  };
}

/// 参考图集页悬浮切换（`lib/pages/local_library_illust_switcher.dart`）：
/// 常态半透明 0.5，展开 / 按住 1.0；透明度过渡 120ms，点 / 滚外部收起。
const double _pickSelectorIdleOpacity = 0.5;
const Duration _pickSelectorOpacityDuration = Duration(milliseconds: 120);
const Duration _pickSelectorExpandDuration = Duration(milliseconds: 180);

enum _FavoriteTab { defaultTab, author, collection }

extension _FavoriteTabX on _FavoriteTab {
  String get label => switch (this) {
        _FavoriteTab.defaultTab => '默认',
        _FavoriteTab.author => '分类-作者',
        _FavoriteTab.collection => '合集收藏',
      };

  String get keyName => switch (this) {
        _FavoriteTab.defaultTab => 'default',
        _FavoriteTab.author => 'author',
        _FavoriteTab.collection => 'collection',
      };
}

enum _FolderSortMode { defaultOrder, title, author, source }

extension _FolderSortModeX on _FolderSortMode {
  String get label => switch (this) {
        _FolderSortMode.defaultOrder => '默认顺序',
        _FolderSortMode.title => '标题',
        _FolderSortMode.author => '作者',
        _FolderSortMode.source => '来源',
      };

  String get keyName => switch (this) {
        _FolderSortMode.defaultOrder => 'default',
        _FolderSortMode.title => 'title',
        _FolderSortMode.author => 'author',
        _FolderSortMode.source => 'source',
      };
}

class _PickFolder {
  const _PickFolder(this.name, this.items);

  final String name;
  final List<ShareItem> items;
}

/// 收藏夹按预览样目现算：默认/作者分组来自真实字段；合集收藏是策划好的
/// 小书单（仍是同一批本地收藏条目，点进去可多选）。
List<_PickFolder> _foldersFor(_FavoriteTab tab, List<ShareItem> favorites) {
  List<ShareItem> match(bool Function(ShareItem item) test) => <ShareItem>[
        for (final ShareItem item in favorites)
          if (test(item)) item,
      ];

  List<ShareItem> byTitles(List<String> titles) => <ShareItem>[
        for (final String title in titles)
          for (final ShareItem item in favorites)
            if (item.title == title) item,
      ];

  switch (tab) {
    case _FavoriteTab.defaultTab:
      return <_PickFolder>[
        _PickFolder('短篇', match((ShareItem item) => item.tag == '短篇')),
        _PickFolder('画集', match((ShareItem item) => item.tag == '画集')),
        _PickFolder(
          '午后',
          match((ShareItem item) => item.sourceTags.contains('午后')),
        ),
        _PickFolder(
          '治愈',
          match((ShareItem item) => item.sourceTags.contains('治愈')),
        ),
        _PickFolder(
          '猫',
          match(
            (ShareItem item) =>
                item.title.contains('猫') || item.sourceTags.contains('猫'),
          ),
        ),
        _PickFolder(
          '深夜',
          match((ShareItem item) => item.sourceTags.contains('深夜')),
        ),
      ];
    case _FavoriteTab.author:
      final Map<String, List<ShareItem>> grouped = <String, List<ShareItem>>{};
      for (final ShareItem item in favorites) {
        (grouped[item.author] ??= <ShareItem>[]).add(item);
      }
      return <_PickFolder>[
        for (final MapEntry<String, List<ShareItem>> entry in grouped.entries)
          _PickFolder(entry.key, entry.value),
      ];
    case _FavoriteTab.collection:
      return <_PickFolder>[
        _PickFolder(
          '周末书单',
          byTitles(<String>[
            '猫与旧书店',
            '纸上花园',
            '夏日汽水',
            '旧唱片店',
            '午后的面包店',
          ]),
        ),
        _PickFolder(
          '海边来信',
          byTitles(<String>['海边的邮局', '窗台上的盆栽', '巷口的白猫']),
        ),
        _PickFolder(
          '夜色与月光',
          byTitles(<String>[
            '月色不合时宜',
            '雨停之前别回去',
            '月亮背面',
            '午夜便利店',
            '深夜的借阅卡',
          ]),
        ),
        _PickFolder('全部收藏', favorites),
      ];
  }
}

/// 打开「添加作品」选择页。返回选中的作品（按选择顺序）；返回取消返回 null。
Future<List<ShareItem>?> showEditorPickItemsPage(
  BuildContext context, {
  required Set<String> existingTitles,
}) {
  return Navigator.of(context).push<List<ShareItem>>(
    MaterialPageRoute<List<ShareItem>>(
      builder: (BuildContext context) =>
          EditorPickItemsPage(existingTitles: existingTitles),
    ),
  );
}

class EditorPickItemsPage extends StatefulWidget {
  const EditorPickItemsPage({super.key, required this.existingTitles});

  /// 当前清单里已有的作品标题（标「已加入」且不可再选）。
  final Set<String> existingTitles;

  @override
  State<EditorPickItemsPage> createState() => _EditorPickItemsPageState();
}

class _EditorPickItemsPageState extends State<EditorPickItemsPage> {
  late final List<ShareItem> _downloaded;
  late final List<ShareItem> _favorites;
  late final Set<String> _downloadedTitles;
  late final Set<String> _favoriteTitles;
  late final Map<String, ShareItem> _itemsByTitle;

  /// 按选择顺序存标题（LinkedHashSet）；跨来源选到同一本只算一次。
  final Set<String> _selectedTitles = <String>{};

  EditorPickSource _source = EditorPickSource.downloaded;
  bool _selectorExpanded = false;
  bool _selectorPressed = false;

  _FavoriteTab _favTab = _FavoriteTab.defaultTab;
  _PickFolder? _openFolder;
  _FolderSortMode _folderSort = _FolderSortMode.defaultOrder;
  bool _favSearchExpanded = false;
  bool _folderItemSearchExpanded = false;
  bool _downloadedSearchExpanded = false;
  final TextEditingController _favSearchController = TextEditingController();
  final TextEditingController _folderItemSearchController =
      TextEditingController();
  final TextEditingController _downloadedSearchController =
      TextEditingController();

  @override
  void initState() {
    super.initState();
    _downloaded = editorPickCandidatesFor(EditorPickSource.downloaded);
    _favorites = editorPickCandidatesFor(EditorPickSource.localFavorites);
    _downloadedTitles = <String>{
      for (final ShareItem item in _downloaded) item.title,
    };
    _favoriteTitles = <String>{
      for (final ShareItem item in _favorites) item.title,
    };
    _itemsByTitle = <String, ShareItem>{
      for (final ShareItem item in _downloaded) item.title: item,
      for (final ShareItem item in _favorites) item.title: item,
    };
  }

  @override
  void dispose() {
    _favSearchController.dispose();
    _folderItemSearchController.dispose();
    _downloadedSearchController.dispose();
    super.dispose();
  }

  bool _isAdded(ShareItem item) => widget.existingTitles.contains(item.title);

  bool _isSelected(ShareItem item) =>
      !_isAdded(item) && _selectedTitles.contains(item.title);

  void _toggle(ShareItem item) {
    if (_isAdded(item)) return;
    setState(() {
      if (!_selectedTitles.remove(item.title)) {
        _selectedTitles.add(item.title);
      }
    });
  }

  int get _downloadedSelected => _selectedTitles
      .where((String title) => _downloadedTitles.contains(title))
      .length;

  int get _favoritesSelected => _selectedTitles
      .where((String title) => _favoriteTitles.contains(title))
      .length;

  List<ShareItem> get _selectedItems => <ShareItem>[
        for (final String title in _selectedTitles)
          if (_itemsByTitle[title] != null) _itemsByTitle[title]!,
      ];

  void _selectSource(EditorPickSource next) {
    if (_source == next && _openFolder == null && !_selectorExpanded) return;
    setState(() {
      _source = next;
      _selectorExpanded = false;
      _selectorPressed = false;
      _openFolder = null;
      _favSearchExpanded = false;
      _favSearchController.clear();
      _downloadedSearchExpanded = false;
      _downloadedSearchController.clear();
      _folderItemSearchExpanded = false;
      _folderItemSearchController.clear();
    });
  }

  void _enterFolder(_PickFolder folder) {
    setState(() {
      _selectorExpanded = false;
      _openFolder = folder;
      _folderItemSearchExpanded = false;
      _folderItemSearchController.clear();
    });
  }

  void _closeFolder() {
    setState(() {
      _openFolder = null;
      _folderItemSearchExpanded = false;
      _folderItemSearchController.clear();
    });
  }

  Future<void> _showFolderSortSheet() async {
    final ColorScheme cs = Theme.of(context).colorScheme;
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      backgroundColor: cs.surfaceContainerLow,
      barrierColor: cs.scrim.withValues(alpha: 0.40),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(PlazaRadius.sheet),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      builder: (BuildContext sheetContext) {
        return SafeArea(
          top: false,
          child: Padding(
            key: const ValueKey<String>('editor-pick-folder-sort-sheet'),
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 14),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: cs.outlineVariant,
                      borderRadius: BorderRadius.circular(PlazaRadius.pill),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '排序',
                  style: PlazaType.screenTitle(context).copyWith(fontSize: 18),
                ),
                const SizedBox(height: 6),
                for (final _FolderSortMode mode in _FolderSortMode.values)
                  InkWell(
                    key: ValueKey<String>(
                      'editor-pick-folder-sort-${mode.keyName}',
                    ),
                    borderRadius: BorderRadius.circular(12),
                    onTap: () {
                      setState(() => _folderSort = mode);
                      Navigator.of(sheetContext).pop();
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 12,
                      ),
                      child: Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              mode.label,
                              style: PlazaType.body(context).copyWith(
                                fontSize: 14,
                                fontWeight: _folderSort == mode
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                              ),
                            ),
                          ),
                          if (_folderSort == mode)
                            Icon(
                              Icons.check_rounded,
                              size: 18,
                              color: cs.primary,
                            ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _toggleFavSearch() {
    setState(() {
      _favSearchExpanded = !_favSearchExpanded;
      if (!_favSearchExpanded) _favSearchController.clear();
    });
  }

  void _toggleFolderItemSearch() {
    setState(() {
      _folderItemSearchExpanded = !_folderItemSearchExpanded;
      if (!_folderItemSearchExpanded) _folderItemSearchController.clear();
    });
  }

  void _toggleDownloadedSearch() {
    setState(() {
      _downloadedSearchExpanded = !_downloadedSearchExpanded;
      if (!_downloadedSearchExpanded) _downloadedSearchController.clear();
    });
  }

  void _toggleSelectorExpanded() {
    setState(() => _selectorExpanded = !_selectorExpanded);
  }

  void _collapseSelector() {
    if (!_selectorExpanded) return;
    setState(() {
      _selectorExpanded = false;
      _selectorPressed = false;
    });
  }

  void _setSelectorPressed(bool value) {
    if (_selectorPressed == value) return;
    setState(() => _selectorPressed = value);
  }

  void _confirm() {
    if (_selectedTitles.isEmpty) return;
    Navigator.of(context).pop(_selectedItems);
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey<String>('editor-pick-page'),
      backgroundColor: cs.surface,
      body: SafeArea(
        child: Stack(
          children: <Widget>[
            Column(
              children: <Widget>[
                _buildTopBar(context),
                Expanded(
                  child: _source == EditorPickSource.downloaded
                      ? _buildDownloadedView(context)
                      : _buildFavoritesView(context),
                ),
                _buildBottomBar(context),
              ],
            ),
            Positioned(
              right: 16,
              bottom: 88,
              child: _buildSelector(context),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopBar(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 8, 0),
      child: SizedBox(
        height: 48,
        child: Row(
          children: <Widget>[
            IconButton(
              key: const ValueKey<String>('editor-pick-back'),
              onPressed: () => Navigator.of(context).pop(),
              tooltip: '返回',
              icon: Icon(Icons.arrow_back_rounded, color: cs.onSurface),
            ),
            const SizedBox(width: 2),
            Expanded(
              child: Text(
                '添加作品',
                key: const ValueKey<String>('editor-pick-title'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PlazaType.screenTitle(context).copyWith(fontSize: 19),
              ),
            ),
            if (_source == EditorPickSource.downloaded)
              IconButton(
                key: const ValueKey<String>(
                  'editor-pick-downloaded-search-toggle',
                ),
                onPressed: _toggleDownloadedSearch,
                tooltip: _downloadedSearchExpanded ? '收起搜索' : '搜索已下载',
                icon: Icon(
                  _downloadedSearchExpanded
                      ? Icons.search_off_rounded
                      : Icons.search_rounded,
                  color: cs.onSurface,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildDownloadedView(BuildContext context) {
    if (_downloaded.isEmpty) {
      return _emptyHint(context, '本地已下载里暂时没有可加入的作品。');
    }
    final String query = _downloadedSearchController.text.trim().toLowerCase();
    final List<ShareItem> visible = query.isEmpty
        ? _downloaded
        : <ShareItem>[
            for (final ShareItem item in _downloaded)
              if (item.title.toLowerCase().contains(query) ||
                  item.author.toLowerCase().contains(query) ||
                  item.sourceTags.any(
                    (String tag) => tag.toLowerCase().contains(query),
                  ))
                item,
          ];
    return Column(
      children: <Widget>[
        if (_downloadedSearchExpanded)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
            child: _PickSearchField(
              key: const ValueKey<String>(
                'editor-pick-downloaded-search-field',
              ),
              controller: _downloadedSearchController,
              hintText: '搜索已下载',
              onChanged: (_) => setState(() {}),
            ),
          ),
        Expanded(
          child: visible.isEmpty
              ? _emptyHint(context, '没有找到匹配的作品。')
              : ListView.builder(
                  key: const ValueKey<String>('editor-pick-downloaded-list'),
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 140),
                  itemCount: visible.length,
                  itemBuilder: (BuildContext context, int index) {
                    final ShareItem item = visible[index];
                    return Padding(
                      key: ValueKey<String>(
                        'editor-pick-downloaded-item-${item.title}',
                      ),
                      padding: const EdgeInsets.only(bottom: 8),
                      child: _PickItemTile(
                        item: item,
                        index: index,
                        added: _isAdded(item),
                        selected: _isSelected(item),
                        locallyDownloaded: true,
                        onTap: () => _toggle(item),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildFavoritesView(BuildContext context) {
    final _PickFolder? folder = _openFolder;
    if (folder != null) return _buildFolderContents(context, folder);
    final List<_PickFolder> all = _foldersFor(_favTab, _favorites);
    final String query = _favSearchController.text.trim().toLowerCase();
    final List<_PickFolder> visible = query.isEmpty
        ? all
        : <_PickFolder>[
            for (final _PickFolder folder in all)
              if (folder.name.toLowerCase().contains(query)) folder,
          ];

    return Column(
      children: <Widget>[
        _buildFavoritesToolbar(context),
        if (_favSearchExpanded)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: _PickSearchField(
              key: const ValueKey<String>('editor-pick-fav-search-field'),
              controller: _favSearchController,
              hintText: '搜索收藏夹',
              onChanged: (_) => setState(() {}),
            ),
          ),
        _buildFavoriteTabs(context),
        Expanded(
          child: visible.isEmpty
              ? _emptyHint(context, '没有找到相关收藏夹。')
              : LayoutBuilder(
                  builder: (BuildContext context, BoxConstraints constraints) {
                    final double cardWidth =
                        ((constraints.maxWidth - 32 - 12) / 2).floorToDouble();
                    return SingleChildScrollView(
                      key: const ValueKey<String>('editor-pick-fav-scroll'),
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 140),
                      child: Wrap(
                        spacing: 12,
                        runSpacing: 10,
                        children: <Widget>[
                          for (final _PickFolder folder in visible)
                            SizedBox(
                              width: cardWidth,
                              child: _PickFolderCard(
                                folder: folder,
                                tab: _favTab,
                                onTap: () => _enterFolder(folder),
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildFavoritesToolbar(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey<String>('editor-pick-fav-toolbar'),
      decoration: BoxDecoration(
        border: Border.symmetric(
          horizontal: BorderSide(
            color: cs.outlineVariant.withValues(alpha: 0.65),
          ),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      child: Row(
        children: <Widget>[
          _PickToolButton(
            key: const ValueKey<String>('editor-pick-fav-search-toggle'),
            icon: Icons.search_rounded,
            label: '搜索',
            active: _favSearchExpanded,
            onTap: _toggleFavSearch,
          ),
          _PickToolButton(
            key: const ValueKey<String>('editor-pick-fav-tier'),
            icon: Icons.folder_copy_outlined,
            label: '档位',
            onTap: () => showPlazaMessage(context, '预览占位：切换收藏夹档位'),
          ),
        ],
      ),
    );
  }

  Widget _buildFavoriteTabs(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return SizedBox(
      height: 44,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          children: <Widget>[
            for (final _FavoriteTab tab in _FavoriteTab.values)
              InkWell(
                key: ValueKey<String>(
                  'editor-pick-fav-tab-${tab.keyName}',
                ),
                borderRadius: BorderRadius.circular(8),
                onTap: () => setState(() => _favTab = tab),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: <Widget>[
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          if (tab == _FavoriteTab.defaultTab) ...<Widget>[
                            Icon(
                              Icons.star_rounded,
                              size: 13,
                              color: _favTab == tab
                                  ? cs.primary
                                  : cs.onSurfaceVariant,
                            ),
                            const SizedBox(width: 2),
                          ],
                          Text(
                            tab.label,
                            style: PlazaType.meta(
                              context,
                              color: _favTab == tab
                                  ? cs.onSurface
                                  : cs.onSurfaceVariant,
                              fontWeight: _favTab == tab
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                            ).copyWith(fontSize: 13),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Container(
                        width: 18,
                        height: 2,
                        decoration: BoxDecoration(
                          color:
                              _favTab == tab ? cs.primary : Colors.transparent,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildFolderContents(BuildContext context, _PickFolder folder) {
    final String query = _folderItemSearchController.text.trim().toLowerCase();
    final List<ShareItem> sorted = List<ShareItem>.of(folder.items);
    switch (_folderSort) {
      case _FolderSortMode.defaultOrder:
        break;
      case _FolderSortMode.title:
        sorted.sort(
          (ShareItem a, ShareItem b) => a.title.compareTo(b.title),
        );
      case _FolderSortMode.author:
        sorted.sort((ShareItem a, ShareItem b) {
          final int byAuthor = a.author.compareTo(b.author);
          return byAuthor != 0 ? byAuthor : a.title.compareTo(b.title);
        });
      case _FolderSortMode.source:
        sorted.sort((ShareItem a, ShareItem b) {
          final String aSource =
              a.sourceName.trim().isNotEmpty ? a.sourceName : a.source;
          final String bSource =
              b.sourceName.trim().isNotEmpty ? b.sourceName : b.source;
          final int bySource = aSource.compareTo(bSource);
          return bySource != 0 ? bySource : a.title.compareTo(b.title);
        });
    }
    final List<ShareItem> visible = query.isEmpty
        ? sorted
        : <ShareItem>[
            for (final ShareItem item in sorted)
              if (item.title.toLowerCase().contains(query) ||
                  item.author.toLowerCase().contains(query) ||
                  item.sourceTags.any(
                    (String tag) => tag.toLowerCase().contains(query),
                  ))
                item,
          ];
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 2, 6, 0),
          child: Row(
            children: <Widget>[
              IconButton(
                key: const ValueKey<String>('editor-pick-folder-back'),
                onPressed: _closeFolder,
                tooltip: '返回收藏夹',
                icon: Icon(Icons.arrow_back_rounded, color: cs.onSurface),
              ),
              Expanded(
                child: Text(
                  folder.name,
                  key: const ValueKey<String>('editor-pick-folder-title'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.itemTitle(context).copyWith(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton(
                key: const ValueKey<String>(
                  'editor-pick-folder-sort-toggle',
                ),
                onPressed: _showFolderSortSheet,
                style: TextButton.styleFrom(
                  minimumSize: const Size(48, 40),
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  foregroundColor: cs.onSurface,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(
                      Icons.sort_rounded,
                      size: 16,
                      color: cs.onSurfaceVariant,
                    ),
                    const SizedBox(width: 4),
                    const Text(
                      '排序',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Icon(
                      Icons.expand_more_rounded,
                      size: 16,
                      color: cs.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
              IconButton(
                key: const ValueKey<String>('editor-pick-folder-search-toggle'),
                onPressed: _toggleFolderItemSearch,
                tooltip: _folderItemSearchExpanded ? '收起搜索' : '搜索收藏夹内容',
                icon: Icon(
                  _folderItemSearchExpanded
                      ? Icons.search_off_rounded
                      : Icons.search_rounded,
                  color: cs.onSurface,
                ),
              ),
            ],
          ),
        ),
        if (_folderItemSearchExpanded)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: _PickSearchField(
              key: const ValueKey<String>('editor-pick-folder-search-field'),
              controller: _folderItemSearchController,
              hintText: '在「${folder.name}」里搜索',
              onChanged: (_) => setState(() {}),
            ),
          ),
        Expanded(
          child: visible.isEmpty
              ? _emptyHint(context, '没有找到匹配的作品。')
              : ListView.builder(
                  key: const ValueKey<String>('editor-pick-folder-list'),
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 140),
                  itemCount: visible.length,
                  itemBuilder: (BuildContext context, int index) {
                    final ShareItem item = visible[index];
                    return Padding(
                      key: ValueKey<String>(
                        'editor-pick-folder-item-${item.title}',
                      ),
                      padding: const EdgeInsets.only(bottom: 8),
                      child: _PickItemTile(
                        item: item,
                        index: index,
                        added: _isAdded(item),
                        selected: _isSelected(item),
                        locallyDownloaded: PlazaLocalLibraryStore.instance
                            .isLocallyDownloaded(item),
                        onTap: () => _toggle(item),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildBottomBar(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final int count = _selectedTitles.length;
    return Container(
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(
          top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.65)),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              count == 0 ? '点选想加入的作品' : '已选 $count 部',
              key: const ValueKey<String>('editor-pick-selection'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: PlazaType.meta(
                context,
                color: count == 0 ? cs.onSurfaceVariant : cs.onSurface,
                fontWeight: FontWeight.w600,
              ).copyWith(fontSize: 12.5),
            ),
          ),
          const SizedBox(width: 10),
          FilledButton(
            key: const ValueKey<String>('editor-pick-confirm'),
            onPressed: count == 0 ? null : _confirm,
            style: FilledButton.styleFrom(
              minimumSize: const Size(120, 48),
              padding: const EdgeInsets.symmetric(horizontal: 16),
            ),
            child: Text(
              count == 0 ? '添加作品' : '添加 $count 部作品',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSelector(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool highlighted = _selectorExpanded || _selectorPressed;
    final Widget options = Padding(
      key: const ValueKey<String>('editor-pick-selector-options'),
      padding: const EdgeInsets.only(top: 6, right: 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: <Widget>[
          _PickSelectorOption(
            key: const ValueKey<String>('editor-pick-selector-downloaded'),
            icon: EditorPickSource.downloaded.icon,
            label: EditorPickSource.downloaded.label,
            count: _downloadedSelected,
            countKey: const ValueKey<String>('editor-pick-count-downloaded'),
            active: _source == EditorPickSource.downloaded,
            onTap: () => _selectSource(EditorPickSource.downloaded),
          ),
          const SizedBox(height: 10),
          _PickSelectorOption(
            key: const ValueKey<String>('editor-pick-selector-favorites'),
            icon: EditorPickSource.localFavorites.icon,
            label: EditorPickSource.localFavorites.label,
            count: _favoritesSelected,
            countKey: const ValueKey<String>('editor-pick-count-favorites'),
            active: _source == EditorPickSource.localFavorites,
            onTap: () => _selectSource(EditorPickSource.localFavorites),
          ),
          const SizedBox(height: 10),
          _PickSelectorOption(
            key: const ValueKey<String>('editor-pick-selector-list'),
            icon: Icons.checklist_rounded,
            label: '清单',
            count: 0,
            countKey: const ValueKey<String>('editor-pick-count-list'),
            active: false,
            showBadge: false,
            onTap: _openSelectedSheet,
          ),
          const SizedBox(height: 2),
        ],
      ),
    );
    final Widget fab = Stack(
      clipBehavior: Clip.none,
      children: <Widget>[
        Listener(
          onPointerDown: (_) => _setSelectorPressed(true),
          onPointerUp: (_) => _setSelectorPressed(false),
          onPointerCancel: (_) => _setSelectorPressed(false),
          child: Material(
            color: cs.primaryContainer,
            elevation: 6,
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: const ValueKey<String>('editor-pick-selector-fab'),
              customBorder: const CircleBorder(),
              onTap: _toggleSelectorExpanded,
              child: SizedBox(
                width: 56,
                height: 56,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    Icon(
                      _source.icon,
                      size: 22,
                      color: cs.onPrimaryContainer,
                    ),
                    Text(
                      _source.label,
                      style: TextStyle(
                        fontSize: 10,
                        height: 1.1,
                        color: cs.onPrimaryContainer,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (_selectedTitles.isNotEmpty)
          Positioned(
            top: -5,
            right: -5,
            child: _PickCountBadge(
              key: const ValueKey<String>('editor-pick-count-fab'),
              count: _selectedTitles.length,
              filled: true,
            ),
          ),
      ],
    );

    return TapRegion(
      // 与图集页一致：展开后点击或滚动外部任意位置都自动收起（不吞底层手势）。
      onTapOutside: _selectorExpanded ? (_) => _collapseSelector() : null,
      child: AnimatedOpacity(
        key: const ValueKey<String>('editor-pick-selector-opacity'),
        opacity: highlighted ? 1.0 : _pickSelectorIdleOpacity,
        duration: _pickSelectorOpacityDuration,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: <Widget>[
            AnimatedSize(
              duration: _pickSelectorExpandDuration,
              curve: Curves.easeOutCubic,
              alignment: Alignment.bottomRight,
              child: AnimatedSwitcher(
                duration: _pickSelectorExpandDuration,
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                layoutBuilder: (
                  Widget? currentChild,
                  List<Widget> previousChildren,
                ) {
                  return Stack(
                    alignment: Alignment.bottomRight,
                    clipBehavior: Clip.none,
                    children: <Widget>[
                      ...previousChildren,
                      if (currentChild != null) currentChild,
                    ],
                  );
                },
                transitionBuilder: (
                  Widget child,
                  Animation<double> animation,
                ) {
                  return FadeTransition(
                    opacity: animation,
                    child: SlideTransition(
                      position: Tween<Offset>(
                        begin: const Offset(0, 0.16),
                        end: Offset.zero,
                      ).animate(animation),
                      child: child,
                    ),
                  );
                },
                child: _selectorExpanded
                    ? options
                    : const SizedBox.shrink(
                        key: ValueKey<String>(
                          'editor-pick-selector-options-hidden',
                        ),
                      ),
              ),
            ),
            fab,
          ],
        ),
      ),
    );
  }

  Future<void> _openSelectedSheet() async {
    setState(() {
      _selectorExpanded = false;
      _selectorPressed = false;
    });
    final ColorScheme cs = Theme.of(context).colorScheme;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: cs.surfaceContainerLow,
      barrierColor: cs.scrim.withValues(alpha: 0.40),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(PlazaRadius.sheet),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      builder: (BuildContext sheetContext) {
        return StatefulBuilder(
          builder: (
            BuildContext context,
            void Function(void Function()) setSheetState,
          ) {
            final List<ShareItem> items = _selectedItems;
            return SafeArea(
              top: false,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * 0.68,
                ),
                child: Padding(
                  key: const ValueKey<String>('editor-pick-selected-sheet'),
                  padding: const EdgeInsets.fromLTRB(20, 8, 12, 14),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Center(
                        child: Container(
                          width: 36,
                          height: 4,
                          decoration: BoxDecoration(
                            color: cs.outlineVariant,
                            borderRadius: BorderRadius.circular(
                              PlazaRadius.pill,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              '清单',
                              key: const ValueKey<String>(
                                'editor-pick-selected-title',
                              ),
                              style: PlazaType.screenTitle(context).copyWith(
                                fontSize: 18,
                              ),
                            ),
                          ),
                          Text(
                            '已选 ${items.length} 部',
                            key: const ValueKey<String>(
                              'editor-pick-selected-count',
                            ),
                            style: PlazaType.meta(context).copyWith(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          IconButton(
                            key: const ValueKey<String>(
                              'editor-pick-selected-close',
                            ),
                            tooltip: '关闭清单',
                            onPressed: () => Navigator.of(context).pop(),
                            icon: Icon(
                              Icons.close_rounded,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                      if (items.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 28),
                          child: Text(
                            '还没有选中任何作品。\n回到列表点选后，这里只显示选中的条目。',
                            textAlign: TextAlign.center,
                            style: PlazaType.meta(context).copyWith(
                              fontSize: 12.5,
                              height: 1.6,
                            ),
                          ),
                        )
                      else
                        Flexible(
                          child: ListView.builder(
                            key: const ValueKey<String>(
                              'editor-pick-selected-list',
                            ),
                            shrinkWrap: true,
                            padding: const EdgeInsets.only(right: 8),
                            itemCount: items.length,
                            itemBuilder: (BuildContext context, int index) {
                              final ShareItem item = items[index];
                              final List<String> sources = <String>[
                                if (_downloadedTitles.contains(item.title))
                                  '已下载',
                                if (_favoriteTitles.contains(item.title))
                                  '本地收藏',
                              ];
                              return Padding(
                                key: ValueKey<String>(
                                  'editor-pick-selected-item-${item.title}',
                                ),
                                padding: const EdgeInsets.symmetric(
                                  vertical: 6,
                                ),
                                child: Row(
                                  children: <Widget>[
                                    CoverArt(
                                      motif: item.motif,
                                      glyph: coverGlyphFor(item.title),
                                      width: 30,
                                      height: 40,
                                      borderRadius: 6,
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: <Widget>[
                                          Text(
                                            item.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: PlazaType.itemTitle(context)
                                                .copyWith(fontSize: 14),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            '${item.author} · ${sources.join(' / ')}'
                                            '${item.safe ? '' : ' · 仅 R18'}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: PlazaType.meta(context)
                                                .copyWith(fontSize: 11.5),
                                          ),
                                        ],
                                      ),
                                    ),
                                    IconButton(
                                      key: ValueKey<String>(
                                        'editor-pick-selected-remove-${item.title}',
                                      ),
                                      tooltip: '从选择中移除',
                                      onPressed: () {
                                        setState(() {
                                          _selectedTitles.remove(item.title);
                                        });
                                        setSheetState(() {});
                                      },
                                      icon: Icon(
                                        Icons.close_rounded,
                                        size: 18,
                                        color: cs.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                        ),
                      const SizedBox(height: 6),
                      Align(
                        alignment: Alignment.centerRight,
                        child: Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: TextButton(
                            key: const ValueKey<String>(
                              'editor-pick-selected-done',
                            ),
                            onPressed: () => Navigator.of(context).pop(),
                            child: Text(
                              '完成',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: cs.primary,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _emptyHint(BuildContext context, String text) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: PlazaType.body(context).copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

class _PickItemTile extends StatelessWidget {
  const _PickItemTile({
    required this.item,
    required this.index,
    required this.added,
    required this.selected,
    required this.locallyDownloaded,
    required this.onTap,
  });

  final ShareItem item;
  final int index;
  final bool added;
  final bool selected;
  final bool locallyDownloaded;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    Widget tile = ShareItemTile(
      index: index,
      item: item,
      selected: selected,
      selectionMode: true,
      selectionSelected: selected,
      locallyDownloaded: locallyDownloaded,
      onTap: onTap,
    );
    if (!added) {
      // 选中样式与真实 App 一致：整卡浅紫底高亮（ShareItemTile.selected），
      // 不再叠额外的勾选 / 加号圆圈。
      return tile;
    }
    return Stack(
      children: <Widget>[
        IgnorePointer(
          child: Opacity(opacity: 0.55, child: tile),
        ),
        Positioned(
          left: 12,
          top: 10,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(PlazaRadius.pill),
            ),
            child: Text(
              '已加入',
              style: PlazaType.meta(
                context,
                color: cs.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ).copyWith(fontSize: 11),
            ),
          ),
        ),
      ],
    );
  }
}

class _PickSelectorOption extends StatelessWidget {
  const _PickSelectorOption({
    super.key,
    required this.icon,
    required this.label,
    required this.count,
    required this.countKey,
    required this.active,
    required this.onTap,
    this.showBadge = true,
  });

  final IconData icon;
  final String label;
  final int count;
  final Key countKey;
  final bool active;
  final VoidCallback onTap;

  /// 清单入口不显示角标（已下载 / 收藏才各有数量）。
  final bool showBadge;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Color fg = active ? cs.onPrimaryContainer : cs.onSurface;
    return Stack(
      clipBehavior: Clip.none,
      children: <Widget>[
        Material(
          color: active ? cs.primaryContainer : cs.surfaceContainerHighest,
          elevation: 4,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(icon, size: 20, color: fg),
                  const SizedBox(width: 8),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                      color: fg,
                    ),
                  ),
                  if (active) ...<Widget>[
                    const SizedBox(width: 6),
                    Icon(Icons.check, size: 16, color: fg),
                  ],
                ],
              ),
            ),
          ),
        ),
        if (showBadge && count > 0)
          Positioned(
            top: -5,
            right: -5,
            child: _PickCountBadge(
              key: countKey,
              count: count,
              filled: true,
            ),
          ),
      ],
    );
  }
}

class _PickCountBadge extends StatelessWidget {
  const _PickCountBadge({
    super.key,
    required this.count,
    this.filled = false,
  });

  final int count;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      constraints: const BoxConstraints(minWidth: 20),
      height: 20,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        color: filled ? cs.primary : cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(PlazaRadius.pill),
      ),
      alignment: Alignment.center,
      child: Text(
        '$count',
        maxLines: 1,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          color: filled ? cs.onPrimary : cs.onSurface,
        ),
      ),
    );
  }
}

class _PickFolderCard extends StatelessWidget {
  const _PickFolderCard({
    required this.folder,
    required this.tab,
    required this.onTap,
  });

  final _PickFolder folder;
  final _FavoriteTab tab;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: cs.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey<String>(
          'editor-pick-folder-${tab.keyName}-${folder.name}',
        ),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 11, 10, 11),
          child: Row(
            children: <Widget>[
              Icon(Icons.folder_rounded, size: 22, color: cs.primary),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  folder.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.itemTitle(context).copyWith(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: cs.secondaryContainer,
                  borderRadius: BorderRadius.circular(PlazaRadius.pill),
                ),
                child: Text(
                  '${folder.items.length}',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: cs.onSecondaryContainer,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PickToolButton extends StatelessWidget {
  const _PickToolButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Color fg = active ? cs.primary : cs.onSurfaceVariant;
    return Expanded(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 7),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: 20, color: fg),
              const SizedBox(height: 2),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PickSearchField extends StatelessWidget {
  const _PickSearchField({
    super.key,
    required this.controller,
    required this.hintText,
    required this.onChanged,
  });

  final TextEditingController controller;
  final String hintText;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return TextField(
      controller: controller,
      autofocus: true,
      onChanged: onChanged,
      textInputAction: TextInputAction.search,
      style: PlazaType.body(context).copyWith(fontSize: 13.5),
      decoration: InputDecoration(
        isDense: true,
        hintText: hintText,
        hintStyle: PlazaType.meta(context).copyWith(fontSize: 12.5),
        prefixIcon: Icon(
          Icons.search_rounded,
          size: 18,
          color: cs.onSurfaceVariant,
        ),
        prefixIconConstraints: const BoxConstraints(minWidth: 36),
        filled: true,
        fillColor: cs.surface,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 11,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: cs.outlineVariant),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: cs.primary, width: 1.4),
        ),
      ),
    );
  }
}
