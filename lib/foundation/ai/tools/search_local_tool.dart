import 'package:picakeep/foundation/ai/local_library_ai_query.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_search_core.dart';

import '../ai_tool.dart';

class SearchLocalTool extends AiTool {
  const SearchLocalTool();

  @override
  String get name => 'search_local';

  @override
  String get description => '搜索本地库、收藏夹和阅读历史。';

  @override
  Map<String, Object?> get parametersSchema => const {
        'type': 'object',
        'properties': {
          'keyword': {'type': 'string', 'description': '搜索关键词'},
          'scope': {
            'type': 'string',
            'enum': [
              '全部',
              '库',
              '收藏',
              '历史',
              'all',
              'library',
              'favorites',
              'history'
            ],
            'description': '搜索范围，默认全部',
          },
        },
        'required': ['keyword'],
      };

  @override
  Future<AiToolResult> execute(Map<String, dynamic> args) async {
    final keyword = args['keyword']?.toString().trim() ?? '';
    if (keyword.isEmpty) {
      return const AiToolResult.failure('keyword is required');
    }
    final scope = _normalizeScope(args['scope']);
    if (scope == null) return const AiToolResult.failure('unsupported scope');

    final items = <Map<String, Object?>>[];
    final seen = <String>{};
    final localManager = LocalLibraryManager();
    await localManager.ensureLoaded();

    if (scope == _Scope.all || scope == _Scope.favorites) {
      // 只读工具：已 ready 就不再 init。`LocalFavoritesManager.init()` 会重开两库并
      // 重跑 schema 修补/迁移/归属收敛，模型一轮里可能连续调多次本工具，无条件
      // init 会把用户的收藏写操作反复挡在队列后面。`ensureReady()` 已 ready 时只等
      // 一次上下文租约，未 ready 时才初始化。
      final favManager = LocalFavoritesManager();
      await favManager.ensureReady();
      for (final fav in favManager.search(keyword)) {
        final comic = fav.comic;
        final localItem =
            localManager.findCachedByCandidates(comic.candidateDownloadIds());
        final id = 'fav_${comic.type.key}_${comic.target}';
        if (!seen.add(id)) continue;
        items.add({
          'id': comic.target,
          'title': comic.name,
          'author': comic.author,
          'source': _favoriteSourceLine(comic.type.name, fav.folder),
          'downloaded': localItem != null,
        });
      }
    }

    if (scope == _Scope.all || scope == _Scope.library) {
      final showAllDatabaseRecords = localManager.showAllDatabaseRecords;
      for (final item in await localManager.getAll()) {
        if (_shouldHideDownloadedItem(item, showAllDatabaseRecords)) continue;
        if (!matchesLocalDownloadedItem(item, keyword)) continue;
        final id = 'local_${item.id}';
        if (!seen.add(id)) continue;
        items.add(_downloadedItemJson(item));
      }
    }

    if (scope == _Scope.all || scope == _Scope.history) {
      final historyManager = HistoryManager();
      if (historyManager.isInitialized) {
        for (final h in historyManager.getAll()) {
          if (!_matchesHistory(h, keyword)) continue;
          final id = 'history_${h.target}';
          if (!seen.add(id)) continue;
          final localItem =
              localManager.findCachedByCandidates(h.candidateDownloadIds());
          items.add({
            'id': h.target,
            'title': h.title,
            'author': h.subtitle,
            'source': '${h.type.name} · 历史',
            'downloaded': localItem != null,
          });
        }
      }
    }

    return AiToolResult.success({'items': items});
  }

  /// 收藏项的人读来源行：`来源 · 分组/收藏夹`（分组取不到时退回 `来源 · 收藏夹`）。
  ///
  /// 分组只在**真取到**时才拼进去：服务未就绪或该夹不在已提交快照里就省略，
  /// 不猜成默认分组。保持既有 `A · B` 的分隔风格，旧格式仍可被模型读懂。
  String _favoriteSourceLine(String sourceName, String folder) {
    final groupName = aiFavoriteGroupOf(folder).groupName;
    if (groupName == null) {
      return '$sourceName · $folder';
    }
    return '$sourceName · $groupName/$folder';
  }

  Map<String, Object?> _downloadedItemJson(DownloadedItem item) => {
        'id': item.id,
        'title': item.name,
        'author': resolveDownloadedAuthors(item),
        'source': item.sourceDisplayName,
        'downloaded': true,
      };

  bool _shouldHideDownloadedItem(
    DownloadedItem item,
    bool showAllDatabaseRecords,
  ) {
    return !showAllDatabaseRecords &&
        item is LocalLibraryComicItem &&
        item.isManagedDownloadItem &&
        !item.localStorageExists;
  }

  bool _matchesHistory(History h, String keyword) {
    final words = keyword
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((e) => e.isNotEmpty)
        .toList();
    if (words.isEmpty) return true;
    final terms = [
      h.title,
      h.subtitle,
      h.target,
      h.type.name,
    ].map((e) => e.toLowerCase()).toList();
    return words.every((word) => terms.any((term) => term.contains(word)));
  }

  _Scope? _normalizeScope(Object? value) {
    final raw = value?.toString().trim().toLowerCase();
    if (raw == null || raw.isEmpty || raw == '全部' || raw == 'all') {
      return _Scope.all;
    }
    if (raw == '库' || raw == '本地库' || raw == 'library') {
      return _Scope.library;
    }
    if (raw == '收藏' || raw == '收藏夹' || raw == 'favorites') {
      return _Scope.favorites;
    }
    if (raw == '历史' || raw == 'history') {
      return _Scope.history;
    }
    return null;
  }
}

enum _Scope { all, library, favorites, history }
