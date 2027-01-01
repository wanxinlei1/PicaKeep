import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:picakeep/components/comic_selection_frame.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/layout.dart';
import 'package:picakeep/components/library_view_selector.dart';
import 'package:picakeep/components/local_favorites_sort_sheet.dart';
import 'package:picakeep/foundation/local_favorites_sort.dart';
import 'package:picakeep/foundation/local_search_cover.dart';
import 'package:picakeep/foundation/local_search_data_source.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:picakeep/pages/favorites/favorite_group_bridge.dart';
import 'package:picakeep/pages/favorites/favorite_group_folder_tile.dart';
import 'package:picakeep/pages/favorites/favorite_group_tab_strip.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:picakeep/pages/favorites/main_favorites_page.dart';
import 'package:picakeep/pages/local_library_illust_switcher.dart';
import 'package:picakeep/pages/search_location.dart';

import 'plaza_entry.dart';
import 'plaza_store.dart';

/// 选择期间只读本机库，确认后由调用方一次性合并到当前草稿。
Future<List<PlazaJson>?> pickPlazaItems(
  BuildContext context, {
  List<PlazaJson> existing = const [],
}) =>
    Navigator.of(context).push<List<PlazaJson>>(
      MaterialPageRoute(builder: (_) => _Picker(existing)),
    );

enum _Source {
  downloaded('已下载', Icons.download_outlined),
  favorites('收藏', Icons.bookmark_outline),
  selected('清单', Icons.checklist);

  const _Source(this.label, this.icon);
  final String label;
  final IconData icon;
}

class _Picker extends StatefulWidget {
  const _Picker(this.existing);
  final List<PlazaJson> existing;
  @override
  State<_Picker> createState() => _PickerState();
}

class _PickerState extends State<_Picker> {
  final _covers = LocalSearchCoverResolver();
  final _query = TextEditingController();
  final _viewKey = GlobalKey();
  final _selected = <Object, ({_Source source, PlazaJson entry})>{};
  late final _existing = {
    for (final item in widget.existing)
      if (hasOnlineIdentity(item)) (item['sourceKey'], item['sourceComicId']),
  };
  final _entries = <LocalSearchResult, PlazaJson>{};
  _Source _source = _Source.downloaded;
  FavoriteGroupUiSnapshot? _snapshot;
  String? _group;
  String? _folder;
  bool _loading = true;
  bool _searching = false;
  String? _error;
  var _rows = <LocalSearchResult>[];
  var _sort = LocalFavoritesSort.defaultOrder;
  int _generation = 0;
  Timer? _debounce;
  StreamSubscription<FavoriteGroupUiSnapshot>? _groups;

  bool get _folders => _source == _Source.favorites && _folder == null;
  bool get _hasQuery => _searching && _query.text.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    _groups = FavoriteGroupUiBridge.snapshots.listen((snapshot) {
      if (!mounted || _source != _Source.favorites) return;
      setState(() {
        _snapshot = snapshot;
        if (snapshot.groupById(_group) == null) {
          _group = snapshot.defaultGroupId;
        }
      });
    });
    _load();
  }

  @override
  void dispose() {
    _groups?.cancel();
    _debounce?.cancel();
    _query.dispose();
    _covers.dispose();
    super.dispose();
  }

  Future<void> _load({bool retry = false}) async {
    _debounce?.cancel();
    final generation = ++_generation;
    _covers.cancelPending();
    setState(() {
      _loading = true;
      _error = null;
      _entries.clear();
    });
    try {
      if (_folders) {
        await FavoriteGroupUiBridge.ensureReady();
        if (retry && FavoriteGroupUiBridge.snapshot?.restricted == true) {
          await FavoriteGroupUiBridge.retryRecovery();
        }
        if (!mounted || generation != _generation) return;
        final snapshot = FavoriteGroupUiBridge.snapshot;
        if (snapshot == null || snapshot.restricted) {
          throw StateError('收藏分组暂不可用');
        }
        setState(() {
          _snapshot = snapshot;
          if (snapshot.groupById(_group) == null) {
            _group = snapshot.defaultGroupId;
          }
          _loading = false;
        });
        return;
      }
      final folder = _folder;
      final rows = await LocalSearchDataSource(favoriteFolder: folder).search(
        _query.text,
        folder == null
            ? LocalSearchType.downloadsOnly
            : LocalSearchType.favoritesOnly,
      );
      if (!mounted || generation != _generation) return;
      if (folder != null) {
        final sort = await loadLocalFavoritesSort();
        if (!mounted || generation != _generation) return;
        _sort = sort;
        final byComic = {for (final row in rows) row.favoriteItem!.comic: row};
        final sorted = sortLocalFavoriteItems(byComic.keys.toList(), sort,
            isDownloaded: LocalFavoriteTile.isDownloadedFor);
        _rows = [for (final comic in sorted) byComic[comic]!];
      } else {
        _rows = rows
            .where((row) =>
                row.downloadItem is! RemoteLibraryComicItem &&
                row.downloadItem is! RemoteLibraryRootItem)
            .toList();
      }
      setState(() => _loading = false);
    } catch (_) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = false;
        _error = _folders
            ? FavoriteGroupUiBridge.restrictionReason ?? '暂时无法读取分组'
            : '暂时无法读取本地作品';
      });
    }
  }

  void _navigate(_Source source, {String? folder}) {
    if (source == _Source.selected) {
      _review();
      return;
    }
    FocusScope.of(context).unfocus();
    _source = source;
    _folder = folder;
    _searching = false;
    _query.clear();
    _load();
  }

  void _back() {
    if (_searching) {
      _searching = false;
      _query.clear();
      _load();
    } else if (_folder != null) {
      _navigate(_Source.favorites);
    } else {
      Navigator.pop(context);
    }
  }

  void _filter(String _) {
    _debounce?.cancel();
    if (_folders) {
      setState(() {});
      return;
    }
    _generation++;
    setState(() => _loading = true);
    _debounce = Timer(const Duration(milliseconds: 200), _load);
  }

  Future<void> _pickSort() async {
    final sort = await showLocalFavoritesSortSheet(context, current: _sort);
    if (!mounted || sort == null || sort == _sort) return;
    await saveLocalFavoritesSort(sort);
    if (mounted) await _load();
  }

  void _showScope() {
    showLibraryViewSelector<FavoritesView>(
      context: context,
      anchorContext: _viewKey.currentContext,
      title: '收藏 · 档位',
      selected: FavoritesView.local,
      entries: const [
        LibraryViewSelectorEntry(
            value: FavoritesView.local,
            label: '本地',
            icon: Icons.folder_outlined),
        LibraryViewSelectorEntry(
            value: FavoritesView.remote,
            label: '远程',
            icon: Icons.cloud_outlined,
            enabled: false,
            disabledReason: '只能从本机选择作品'),
      ],
    );
  }

  PlazaJson _entry(LocalSearchResult row) => _entries.putIfAbsent(row, () {
        final favorite = row.favoriteItem?.comic;
        return favorite != null
            ? plazaEntryFromFavorite(favorite)
            : plazaEntryFromDownload(row.downloadItem!);
      });

  // 纯本地条目没有可发布的来源身份。只在选择会话内使用本地 ID 去重。
  Object _key(LocalSearchResult row) {
    final item = _entry(row);
    if (hasOnlineIdentity(item)) {
      return (item['sourceKey'], item['sourceComicId']);
    }
    final favorite = row.favoriteItem?.comic;
    return favorite != null
        ? ('favorite', favorite.type.key, favorite.target)
        : ('download', row.downloadItem!.id);
  }

  void _toggle(LocalSearchResult row) {
    final key = _key(row);
    if (_existing.contains(key)) return;
    if (!_selected.containsKey(key) &&
        _selected.length + widget.existing.length >= 100) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('每份清单最多 100 条')));
      return;
    }
    setState(() {
      if (_selected.remove(key) == null) {
        _selected[key] = (source: _source, entry: _entry(row));
      }
    });
  }

  Future<void> _review() => showModalBottomSheet<void>(
        context: context,
        showDragHandle: true,
        builder: (_) => StatefulBuilder(builder: (_, refresh) {
          final items = _selected.entries.toList();
          return SafeArea(
            child: items.isEmpty
                ? const Center(child: Text('还没有选择作品'))
                : ListView.builder(
                    itemCount: items.length,
                    itemBuilder: (context, index) {
                      final selected = items[index];
                      final row = selected.value.entry;
                      return ListTile(
                        title: Text(row['title']),
                        subtitle: Text([row['author'], row['sourceName']]
                            .where((s) => s != null && s != '')
                            .join(' · ')),
                        trailing: IconButton(
                          icon: const Icon(Icons.remove_circle_outline),
                          tooltip: '移除',
                          onPressed: () {
                            setState(() => _selected.remove(selected.key));
                            refresh(() {});
                          },
                        ),
                      );
                    },
                  ),
          );
        }),
      );

  Widget _folderGrid() {
    final snapshot = _snapshot!;
    final folders = snapshot
        .foldersOf(_group ?? snapshot.defaultGroupId)
        .where((f) => f.folderName
            .toLowerCase()
            .contains(_query.text.trim().toLowerCase()))
        .toList();
    return Column(
      children: [
        FavoritesActionRow(actions: [
          FavoritesActionItem(
              icon: Icons.search,
              label: '搜索',
              onTap: () => setState(() => _searching = true)),
          FavoritesActionItem(
              key: _viewKey,
              icon: Icons.folder_outlined,
              label: '档位',
              onTap: _showScope),
        ]),
        FavoriteGroupTabStrip(
          groups: [
            for (final group in snapshot.groups)
              FavoriteGroupTab(
                  groupId: group.groupId,
                  label: group.displayName,
                  isDefault: group.isDefault,
                  folderCount: group.folderCount),
          ],
          selectedGroupId: _group,
          onSelected: (id) => setState(() => _group = id),
        ),
        Expanded(
            child: folders.isEmpty
                ? const Center(child: Text('没有收藏夹'))
                : GridView.builder(
                    key: PageStorageKey(_group),
                    padding: const EdgeInsets.fromLTRB(8, 8, 8, 100),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 2, mainAxisExtent: 56),
                    itemCount: folders.length,
                    itemBuilder: (context, index) {
                      final name = folders[index].folderName;
                      void open() => _navigate(_Source.favorites, folder: name);
                      return FavoriteGroupFolderTile(
                          folderName: name,
                          count: snapshot.countOf(name),
                          onTap: open,
                          onLongPress: open);
                    },
                  )),
      ],
    );
  }

  Widget _works() {
    if (_rows.isEmpty) return const Center(child: Text('没有符合条件的作品'));
    return GridView.builder(
      key: PageStorageKey((_source, _folder, _query.text)),
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 180),
      gridDelegate: SliverGridDelegateWithComics(),
      itemCount: _rows.length,
      itemBuilder: (context, index) {
        final row = _rows[index];
        final key = _key(row);
        final exists = _existing.contains(key);
        return ComicSelectionFrame(
          selected: exists || _selected.containsKey(key),
          radius: kComicSelectionFrameRadius,
          child: DownloadedComicTile(
            name: row.title,
            author: row.author,
            imagePath: File(''),
            imageProvider: _covers.providerFor(row),
            optimizeCoverDecode: true,
            readingHistoryResolved: true,
            type: row.sourceLabel,
            size: exists ? '已加入' : '',
            tag: row.tags,
            onTap: () => _toggle(row),
            onLongTap: () => _toggle(row),
            onSecondaryTap: (_) => _toggle(row),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final count = _selected.length;
    final filter =
        _hasQuery && !_folders && !_loading && count > 0 && _error == null
            ? _rows.where((row) => _selected.containsKey(_key(row))).toList()
            : <LocalSearchResult>[];
    return PopScope(
      canPop: !_searching && _folder == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
              icon: const Icon(Icons.arrow_back),
              tooltip: '返回',
              onPressed: _back),
          title: _searching
              ? TextField(
                  autofocus: true,
                  controller: _query,
                  onChanged: _filter,
                  decoration: InputDecoration(
                    hintText: _folders
                        ? '搜索收藏夹名'
                        : _folder == null
                            ? '搜索已下载'
                            : '搜索夹内作品',
                    suffixIcon: IconButton(
                        onPressed: () {
                          _query.clear();
                          _filter('');
                        },
                        tooltip: '清空',
                        icon: const Icon(Icons.clear)),
                  ),
                )
              : Text(count > 0 ? '已选择 $count 个项目' : _folder ?? '添加作品'),
          actions: [
            if (_folder != null)
              IconButton(
                  onPressed: _pickSort,
                  tooltip: '排序',
                  icon: const Icon(Icons.sort)),
            if (!_searching && !_folders)
              IconButton(
                  onPressed: () => setState(() => _searching = true),
                  tooltip: '搜索',
                  icon: const Icon(Icons.search)),
          ],
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null
                ? Center(
                    child: TextButton(
                        onPressed: () => _load(retry: true),
                        child: Text('$_error · 重试')))
                : _folders
                    ? _folderGrid()
                    : _works(),
        floatingActionButton: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (filter.isNotEmpty)
                Padding(
                  padding:
                      const EdgeInsets.only(right: illustViewSwitcherEdgeInset),
                  child: SearchLocationLauncher(
                      results: filter, favoriteFolder: _folder),
                ),
              Visibility(
                visible: MediaQuery.viewInsetsOf(context).bottom == 0,
                maintainState: true,
                child: LibrarySourceSwitcher<_Source>(
                  values: _Source.values,
                  current: _source,
                  label: (s) => s.label,
                  icon: (s) => s.icon,
                  total: count,
                  count: (s) =>
                      _selected.values.where((x) => x.source == s).length,
                  bottomPadding: 0,
                  onChanged: _navigate,
                ),
              ),
            ]),
        bottomNavigationBar: SafeArea(
          minimum: const EdgeInsets.all(12),
          child: FilledButton(
            onPressed: count == 0
                ? null
                : () => Navigator.pop(
                    context, [for (final item in _selected.values) item.entry]),
            child: Text(count == 0 ? '点选想加入的作品' : '添加 $count 部作品'),
          ),
        ),
      ),
    );
  }
}
