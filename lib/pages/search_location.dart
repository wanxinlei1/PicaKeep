import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:picakeep/components/local_search/local_search_selection.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart';
import 'package:picakeep/foundation/local_search_data_source.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:picakeep/foundation/venera_import_marker.dart';
import 'package:picakeep/tools/translations.dart';
import 'download_page.dart';
import 'favorites/local_favorites.dart';

/// 记录选定的落点。标题、显示来源和结果下标都不能标识作品。
@immutable
class SearchLocationTarget {
  const SearchLocationTarget.download(String id)
      : downloadId = id,
        folder = null,
        typeKey = null,
        target = null;
  const SearchLocationTarget.favorite(String name, int type, String id)
      : folder = name,
        typeKey = type,
        target = id,
        downloadId = null;
  final String? downloadId;
  final String? folder;
  final int? typeKey;
  final String? target;
}

/// 搜索页持有会话。一次 push 内跨列表替换内容，同列表只递增请求号。
/// 目标页在布局、定位完成后用原序号确认，晚到的回调不会跳过下一本。
class SearchLocationSession extends ChangeNotifier {
  SearchLocationSession(Iterable<SearchLocationTarget> targets)
      : _targets = List.of(targets);
  final List<SearchLocationTarget> _targets;
  int _index = -1, _serial = 0, _direction = 1;
  bool _busy = false;
  int get index => _index;
  int get serial => _serial;
  bool get busy => _busy;
  int get length => _targets.length;
  SearchLocationTarget get current => _targets[index];
  VoidCallback? onMissing;

  void step(int direction) {
    if (busy || length == 0) return;
    _direction = direction;
    _index = index == -1
        ? (direction < 0 ? length - 1 : 0)
        : (index + direction) % length;
    _busy = true;
    _serial++;
    notifyListeners();
  }

  void complete(int request, {bool missing = false}) {
    if (!busy || request != serial) return;
    _busy = false;
    if (missing) {
      _targets.removeAt(index);
      if (length == 0) {
        _index = -1;
      } else {
        _index = (index + (_direction < 0 ? -1 : 0)) % length;
        _serial++;
        _busy = true;
      }
      onMissing?.call();
    }
    notifyListeners();
  }

  void _leave() {
    onMissing = null;
    _busy = false;
    _serial++;
  }
}

/// 滚动到位后先留出约 250ms 缓冲，再开始闪烁高亮，避免列表刚切换完视觉上过急。
const Duration kSearchLocationFlashDelay = Duration(milliseconds: 250);

/// 可取消的定位闪烁延迟器：页面销毁、切换目标或进入多选时必须立即取消，
/// 避免挂起定时器在测试或后台回调里触发异常。
class SearchLocationFlashDelay {
  Timer? _timer;
  Completer<bool>? _completer;

  Future<bool> wait([Duration duration = kSearchLocationFlashDelay]) {
    cancel();
    final completer = Completer<bool>();
    _completer = completer;
    _timer = Timer(duration, () {
      _timer = null;
      if (identical(_completer, completer)) _completer = null;
      if (!completer.isCompleted) completer.complete(true);
    });
    return completer.future;
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
    final completer = _completer;
    _completer = null;
    if (completer != null && !completer.isCompleted) {
      completer.complete(false);
    }
  }
}

class SearchLocationNavigation extends StatelessWidget {
  const SearchLocationNavigation({super.key, required this.session});
  final SearchLocationSession session;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
        listenable: session,
        builder: (context, _) {
          if (session.length == 0) return const SizedBox.shrink();
          if (session.length == 1) {
            return Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: FloatingActionButton.small(
                key: const ValueKey('search-location-relocate-fab'),
                heroTag: null,
                tooltip: '重新定位'.tl,
                onPressed: session.busy ? null : () => session.step(1),
                child: const Icon(Icons.question_mark),
              ),
            );
          }
          return _LocationButtons(
              count: session.length,
              index: session.index,
              onStep: session.busy ? null : session.step);
        });
  }
}

class _LocationButtons extends StatelessWidget {
  const _LocationButtons(
      {required this.count, required this.index, this.onStep});
  final int count, index;
  final ValueChanged<int>? onStep;

  @override
  Widget build(BuildContext context) {
    Widget button(int delta) => IconButton(
          visualDensity: VisualDensity.compact,
          tooltip: delta == 1 ? '定位下一条'.tl : '定位上一条'.tl,
          icon: Icon(
              delta == 1 ? Icons.keyboard_arrow_down : Icons.keyboard_arrow_up),
          onPressed: onStep == null ? null : () => onStep!(delta),
        );
    final semanticLabel = index < 0
        ? '共 @count 条待定位'.tlParams({'count': count.toString()})
        : '第 @current 条，共 @count 条'
            .tlParams({'current': (index + 1).toString(), 'count': count.toString()});
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: count <= 1
          ? FloatingActionButton(
              heroTag: null,
              tooltip: '定位'.tl,
              onPressed: onStep == null ? null : () => onStep!(1),
              child: const Icon(Icons.my_location))
          : Material(
              color: Theme.of(context).colorScheme.secondaryContainer,
              elevation: 3,
              borderRadius: BorderRadius.circular(24),
              child: SizedBox(
                  width: 56,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      button(-1),
                      Semantics(
                        label: semanticLabel,
                        liveRegion: true,
                        child: ExcludeSemantics(
                          child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text('${index < 0 ? "—" : index + 1}/$count',
                                  style:
                                      Theme.of(context).textTheme.labelMedium)),
                        ),
                      ),
                      button(1),
                    ],
                  )),
            ),
    );
  }
}

class _SearchLocationRouteHost extends StatefulWidget {
  const _SearchLocationRouteHost({
    required this.session,
    required this.route,
    required this.onNotify,
  });

  final SearchLocationSession session;
  final Route<void> route;
  final ValueChanged<String> onNotify;

  @override
  State<_SearchLocationRouteHost> createState() =>
      _SearchLocationRouteHostState();
}

class _SearchLocationRouteHostState extends State<_SearchLocationRouteHost> {
  SearchLocationTarget? _lastTarget;

  @override
  void initState() {
    super.initState();
    _syncTarget();
    widget.session.addListener(_syncTarget);
    widget.session.onMissing = _handleMissing;
  }

  @override
  void didUpdateWidget(covariant _SearchLocationRouteHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.session, widget.session)) {
      oldWidget.session.removeListener(_syncTarget);
      if (identical(oldWidget.session.onMissing, _handleMissing)) {
        oldWidget.session.onMissing = null;
      }
      widget.session.addListener(_syncTarget);
      widget.session.onMissing = _handleMissing;
      _syncTarget();
    }
  }

  @override
  void dispose() {
    widget.session.removeListener(_syncTarget);
    if (identical(widget.session.onMissing, _handleMissing)) {
      widget.session.onMissing = null;
    }
    super.dispose();
  }

  void _syncTarget() {
    if (widget.session.length > 0 && widget.session.index >= 0) {
      _lastTarget = widget.session.current;
    }
  }

  void _handleMissing() {
    if (!mounted) return;
    widget.onNotify('作品已失效，已跳过'.tl);
    if (widget.session.length == 0) {
      final navigator = Navigator.maybeOf(context);
      if (navigator == null) return;
      if (widget.route.isCurrent) {
        navigator.pop();
      } else if (widget.route.isActive) {
        navigator.removeRoute(widget.route);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.session,
      builder: (context, _) {
        final target = widget.session.length > 0 && widget.session.index >= 0
            ? widget.session.current
            : _lastTarget;
        if (target == null) {
          return Scaffold(
            appBar: AppBar(title: Text('定位'.tl)),
            body: Center(child: Text('作品已失效'.tl)),
          );
        }
        final folder = target.folder;
        return folder == null
            ? DownloadPage(forceLocal: true, location: widget.session)
            : LocalFavoritesFolder(
                key: ValueKey(folder),
                folderName: folder,
                location: widget.session);
      },
    );
  }
}

/// 仅搜索结果多选时挂载，选择变化时抛弃上一组消歧结果。
class SearchLocationLauncher extends StatefulWidget {
  const SearchLocationLauncher(
      {super.key,
      this.results = const [],
      this.downloadIds = const [],
      this.favoriteFolder});
  final List<LocalSearchResult> results;
  final List<String> downloadIds;
  final String? favoriteFolder;

  @override
  State<SearchLocationLauncher> createState() => _SearchLocationLauncherState();
}

class _SearchLocationLauncherState extends State<SearchLocationLauncher> {
  SearchLocationSession? _session;
  bool _opening = false;
  bool _routeActive = false;
  int _generation = 0;

  @override
  void didUpdateWidget(SearchLocationLauncher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.favoriteFolder != widget.favoriteFolder ||
        !listEquals(oldWidget.results, widget.results) ||
        !listEquals(oldWidget.downloadIds, widget.downloadIds)) {
      _generation++;
      _retireSession();
    }
  }

  @override
  void dispose() {
    _retireSession();
    super.dispose();
  }

  void _retireSession() {
    final session = _session;
    _session = null;
    if (session != null && !_routeActive) {
      session.dispose();
    }
  }

  Future<String?> _choose(String title, List<String> options) =>
      _showLocationChoiceDialog(context, title, options);

  Future<bool> _isDownloadPageLocatable(
    DownloadedItem item, {
    required Set<String>? managedIds,
    required Map<String, VeneraMark> veneraMarks,
  }) async {
    if (item is RemoteLibraryRootItem || item is RemoteLibraryComicItem) {
      return false;
    }
    if (isPixivDownloadedItem(item) ||
        (item is LocalLibraryComicItem && isPixivLocalLibraryItem(item))) {
      return false;
    }
    final id = item.id.trim();
    if (id.isEmpty ||
        id.startsWith('local_album::') ||
        id.startsWith('local_archive::')) {
      return false;
    }
    if (item is LocalLibraryComicItem) {
      final originalId = item.originalId.trim();
      final mark = veneraMarks[originalId.isNotEmpty ? originalId : id];
      if (mark != null && !mark.covered) return false;
      if (managedIds != null && !managedIds.contains(id)) return false;
    }
    return true;
  }

  Future<List<SearchLocationTarget>?> _resolve(int generation) async {
    final selected = <SearchLocationTarget>[
      for (final id in widget.downloadIds)
        if (id.isNotEmpty &&
            !id.startsWith('local_album::') &&
            !id.startsWith('local_archive::'))
          SearchLocationTarget.download(id),
    ];
    final manager = LocalFavoritesManager();
    if (widget.results.any((r) => r.favoriteItem != null)) {
      await manager.ensureReady();
      if (!mounted || generation != _generation) return null;
    }

    Set<String>? managedIds;
    Map<String, VeneraMark> veneraMarks = const <String, VeneraMark>{};
    if (widget.results.any(
        (r) => localSearchDownloadedCopyOf(r) is LocalLibraryComicItem)) {
      try {
        final managed = await LocalLibraryManager().getManagedDownloads();
        managedIds = {for (final item in managed) item.id};
      } catch (_) {
        managedIds = null;
      }
      try {
        veneraMarks = await loadVeneraMarks();
      } catch (_) {
        veneraMarks = const <String, VeneraMark>{};
      }
      if (!mounted || generation != _generation) return null;
    }

    for (final result in widget.results) {
      if (!mounted || generation != _generation) return null;
      final downloadCopy = localSearchDownloadedCopyOf(result);
      final locatableDownload = downloadCopy != null &&
          await _isDownloadPageLocatable(
            downloadCopy,
            managedIds: managedIds,
            veneraMarks: veneraMarks,
          );
      if (!mounted || generation != _generation) return null;
      final id = locatableDownload ? downloadCopy.id : null;
      final comic = result.favoriteItem?.comic;
      final folders = comic == null
          ? <String>[]
          : (widget.favoriteFolder == null
                  ? manager.folderNames
                  : [widget.favoriteFolder!])
              .where((name) =>
                  manager.comicExists(name, comic.target, comic.type.key))
              .toList();
      if (id != null && id.isNotEmpty) {
        if (folders.isNotEmpty) {
          final kind = await _choose(result.title, ['已下载列表'.tl, '收藏夹列表'.tl]);
          if (!mounted || kind == null || generation != _generation) {
            return null;
          }
          if (kind == '已下载列表'.tl) folders.clear();
        }
        if (folders.isEmpty) {
          selected.add(SearchLocationTarget.download(id));
          continue;
        }
      }
      if (folders.isNotEmpty && comic != null) {
        final folder = folders.length == 1
            ? folders.single
            : await _choose(result.title, folders);
        if (!mounted || folder == null || generation != _generation) {
          return null;
        }
        selected.add(SearchLocationTarget.favorite(
            folder, comic.type.key, comic.target));
      }
    }
    return selected;
  }

  void _message(String text) {
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _open(int direction) async {
    if (_opening) return;
    final generation = _generation;
    setState(() => _opening = true);
    FocusScope.of(context).unfocus();
    try {
      if (_session == null || _session!.length == 0) {
        final targets = await _resolve(generation);
        if (!mounted || generation != _generation || targets == null) return;
        if (targets.isEmpty) {
          _message('没有可定位的作品'.tl);
          return;
        }
        if (targets.length <
            widget.results.length + widget.downloadIds.length) {
          _message('部分作品已失效，已跳过'.tl);
        }
        _session = SearchLocationSession(targets);
      }
      final session = _session!;
      session.step(direction);
      final navigator = Navigator.of(context);
      late final MaterialPageRoute<void> route;
      route = MaterialPageRoute<void>(
        builder: (routeContext) => _SearchLocationRouteHost(
          session: session,
          route: route,
          onNotify: (text) {
            ScaffoldMessenger.maybeOf(routeContext)
                ?.showSnackBar(SnackBar(content: Text(text)));
          },
        ),
      );
      _routeActive = true;
      try {
        await navigator.push(route);
        await route.completed;
      } finally {
        _routeActive = false;
        session._leave();
        if (!identical(_session, session) || session.length <= 1) {
          if (identical(_session, session)) _session = null;
          session.dispose();
        }
      }
    } catch (error) {
      if (mounted) _message('无法定位，请刷新搜索结果后重试'.tl);
      debugPrint('Search location: $error');
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final count = widget.results.length + widget.downloadIds.length;
    if (count == 0) return const SizedBox.shrink();
    final session = _session;
    return _LocationButtons(
      count: session != null && session.length > 0 ? session.length : count,
      index: session?.index ?? -1,
      onStep: _opening ? null : _open,
    );
  }
}

Future<String?> _showLocationChoiceDialog(
    BuildContext context, String title, List<String> options) {
  return showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 4),
                Text(
                  '选择定位位置'.tl,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
              ],
            ),
            children: [
              for (final name in options)
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(context, name),
                  child: Text(name),
                ),
              Align(
                alignment: Alignment.centerRight,
                child: Padding(
                  padding: const EdgeInsets.only(right: 12),
                  child: TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: Text('取消'.tl),
                  ),
                ),
              ),
            ],
          ));
}
