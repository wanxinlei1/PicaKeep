import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/eh_site_filter_preference.dart';
import 'package:picakeep/foundation/favorite_query_display.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/foundation/query_collections.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/components/option_chip.dart';
import 'package:picakeep/pages/accounts/account_page_route.dart';
import 'package:picakeep/tools/tags_translation.dart'
    show
        tagTranslations,
        tagTranslateCategory,
        tagNamespacesForChineseCategory,
        loadTagTranslations;

import 'online_search_logic.dart';
import 'online_search_result_page.dart';
import 'package:picakeep/pages/settings/comic_sources_settings.dart';
import 'search_options_form.dart';
import 'search_sources_settings_page.dart';

// ─────────────────────────────────────────────────────────────────────────────
//  辅助类型 & 纯函数
// ─────────────────────────────────────────────────────────────────────────────

/// 标签建议条目。
typedef _TagSug = ({String namespace, String key, String cn});

/// 从已加载的 [tagTranslations] 中按输入词段 [word] 匹配最多 200 条建议。
///
/// 支持三类输入：
/// - 英文 key 前缀/末词匹配：`wi` → `witch`
/// - 中文译名包含匹配：`女巫` → `witch`
/// - 中文分类名展开：`作者/画师/女性/标签` → 对应 namespace 下的英文 key
List<_TagSug> _findTagSuggestions(String word) {
  if (word.isEmpty) return const [];
  final lower = word.toLowerCase();
  final result = <_TagSug>[];

  void addNamespace(String namespace) {
    final map = tagTranslations[namespace];
    if (map == null) return;
    for (final tag in map.entries) {
      if (result.length >= 200) break;
      result.add((namespace: namespace, key: tag.key, cn: tag.value));
    }
  }

  // 输入“作者/画师/女性/标签”等中文分类名时，直接展开相关 namespace。
  final namespaces = tagNamespacesForChineseCategory(word);
  for (final namespace in namespaces) {
    addNamespace(namespace);
    if (result.length >= 200) break;
  }
  if (result.isNotEmpty) return result;

  for (final ns in tagTranslations.entries) {
    for (final tag in ns.value.entries) {
      if (result.length >= 200) break;
      final key = tag.key;
      final cn = tag.value;
      final keyLower = key.toLowerCase();
      final lastWord =
          keyLower.contains(' ') ? keyLower.split(' ').last : keyLower;
      if (keyLower.startsWith(lower) ||
          lastWord.startsWith(lower) ||
          cn.toLowerCase().contains(lower)) {
        result.add((namespace: ns.key, key: key, cn: cn));
      }
    }
    if (result.length >= 200) break;
  }
  return result;
}

/// 剥离已知字母前缀（jm / nh / nhentai 等）→ 纯数字 id。
String _stripIdPrefix(String text) {
  final m = RegExp(r'^[a-zA-Z]*(\d+)$').firstMatch(text);
  return m?.group(1) ?? text;
}

/// 查询收藏是否应在当前可见性下展示。
///
/// `source == null` 的「源不可用」项保留（显示原有提示，便于用户清理）；
/// 源已安装但被 R18 可见性开关隐藏的项不展示，避免从收藏回放绕过入口。
bool _isFavoriteVisible(FavoriteQuery favorite) =>
    favorite.source == null || favorite.source!.isListed;

// ─────────────────────────────────────────────────────────────────────────────
//  OnlineSearchPage
// ─────────────────────────────────────────────────────────────────────────────

class OnlineSearchPage extends StatefulWidget {
  const OnlineSearchPage({super.key});

  @override
  State<OnlineSearchPage> createState() => _OnlineSearchPageState();
}

class _OnlineSearchPageState extends State<OnlineSearchPage> {
  final _logic = OnlineSearchLogic();
  final _keywordController = TextEditingController();

  ComicSource? _source;
  final _drafts = <String, SearchQuery>{};
  bool _submitting = false;
  bool _showAllHistory = false;
  SearchQuery get _draft =>
      _drafts[_source!.key] ?? _logic.initialQuery(_source!);
  List<_TagSug> _suggestions = [];
  bool _tagsReady = false; // tags 是否已加载完毕

  @override
  void initState() {
    super.initState();
    _source = _logic.defaultSource;
    OnlineSearchLogic.historyChanges.addListener(_changed);
    ComicSource.availabilityChanges.addListener(_changed);
    QueryCollections.changes.addListener(_changed);
    App.displaySettingsVersion.addListener(_changed);
    _keywordController.addListener(_onKeywordChanged);
    // 首帧后补探当前默认源（如果是 JS 自定源）的搜索选项组。
    // 放到 addPostFrameCallback 里：initState 期间不能安全触发会影响注册表的
    // 异步操作，而且首帧应当先画出来。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _ensureJsSearchOptions();
    });
    // tags 懒加载；加载完毕后触发一次 setState，确保后续输入能命中数据
    loadTagTranslations().then((_) {
      if (mounted) setState(() => _tagsReady = true);
    }).catchError((_) {});
  }

  /// 当前选中源失效（被隐藏 / 停用 / 登录失效）时，回退到可见的默认源。
  ///
  /// 源列表本身已按 `isListed` 过滤；这里兜底的是「切换 R18 可见性时当前
  /// `_source` 正好是被隐藏源」的场景，避免页面停在空白或残留不可用页签。
  void _ensureAvailableSource() {
    final sources = _logic.loggedInSearchableSources;
    if (_source == null) {
      if (sources.isNotEmpty) _source = _logic.defaultSource;
    } else if (!sources.any((s) => s.key == _source!.key)) {
      _source = _logic.defaultSource;
    }
    final current = _source;
    if (current != null) {
      _source = sources.where((s) => s.key == current.key).firstOrNull;
    }
  }

  void _changed() {
    _ensureAvailableSource();
    // 设置页改了开关 → 源可用性广播 → 页面上仍留存的 EH 草稿要跟随持久化值，
    // 否则内联选项会显示旧值。
    final source = _source;
    final draft = _drafts[source?.key];
    if (source != null && draft != null) {
      final persisted = readEhSiteFilterBypass(source: source);
      if (draft.bypassSiteFilters != persisted) {
        _drafts[source.key] = draft.copyWith(bypassSiteFilters: persisted);
      }
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    OnlineSearchLogic.historyChanges.removeListener(_changed);
    ComicSource.availabilityChanges.removeListener(_changed);
    QueryCollections.changes.removeListener(_changed);
    App.displaySettingsVersion.removeListener(_changed);
    _keywordController.removeListener(_onKeywordChanged);
    _keywordController.dispose();
    super.dispose();
  }

  void _onKeywordChanged() {
    final value = _keywordController.value;
    final cursor =
        value.selection.isValid ? value.selection.start : value.text.length;
    final text = value.text.substring(0, cursor);
    if (!value.composing.isCollapsed) {
      if (_suggestions.isNotEmpty) setState(() => _suggestions = []);
      return;
    }
    final enableSugg = _source?.searchPageData?.enableTagsSuggestions == true;
    final last = value.selection.isValid && !value.selection.isCollapsed
        ? value.text
            .substring(value.selection.start, value.selection.end)
            .trim()
        : text.split(' ').last;
    if (!enableSugg || !_tagsReady || last.isEmpty) {
      if (_suggestions.isNotEmpty) setState(() => _suggestions = []);
      return;
    }
    setState(() => _suggestions = _findTagSuggestions(last));
  }

  Future<void> _search() async {
    if (_submitting) return;
    final source = _source;
    if (source == null) {
      _message('请选择可用的目标源');
      return;
    }
    if (!source.isListed) {
      _message('该来源已隐藏，请先在设置中开启 R18 内置源');
      return;
    }
    SearchQuery query;
    try {
      query = _logic.prepare(
          source, _draft.copyWith(inputKeyword: _keywordController.text));
    } on FormatException catch (e) {
      _message(e.message);
      return;
    }
    // 首页内联勾选也遵循「下一次搜索生效 + 重启保持」：提交时落盘。
    // 写失败只提示，不阻断本次搜索（行为已由 query 携带）。
    if (query.bypassSiteFilters != readEhSiteFilterBypass(source: source)) {
      try {
        await writeEhSiteFilterBypass(source, query.bypassSiteFilters,
            notify: false);
      } catch (error) {
        if (mounted) _message('开关保存失败：$error');
      }
    }
    if (!mounted) return;
    _submitting = true;
    FocusScope.of(context).unfocus();
    try {
      try {
        await _logic.addSearchHistory(query.inputKeyword);
      } catch (_) {
        if (mounted) _message('搜索历史保存失败，本次搜索仍继续');
      }
      if (!mounted) return;
      setState(() => _suggestions = []);
      await Navigator.of(context).push(AppPageRoute(
          builder: (_) => OnlineSearchResultPage(
              source: source,
              keyword: query.inputKeyword,
              option: query.option,
              query: query)));
    } finally {
      _submitting = false;
      if (mounted) setState(() {});
    }
  }

  void _message(String message) => ScaffoldMessenger.of(context)
      .showSnackBar(SnackBar(content: Text(message)));

  /// 选中某个 JS 自定源时，按需补探它的搜索选项组。
  ///
  /// ## 为什么在「选中时」探，而不是进页面时批量探
  ///
  /// `flutter_qjs` 的引擎建在 **UI isolate**，来源里 25+ 个源各建一次会把界面
  /// 卡住数秒。用户通常只用少数几个源，所以只探「当前选中」这一个，探到就写回
  /// 索引（下次冷启动首帧直读，不再需要引擎）。
  ///
  /// 内置源与声明式源不需要探测（它们的选项是静态绑定的），只有
  /// `custom_js_*` 才走这条路径。
  ///
  /// 探测是幂等的：`probeJsOptionGroups` 按源缓存 future，重复调用不会重复建
  /// 引擎；探到结果后 `availabilityChanges` 自增，页面上的监听会触发重建，
  /// 选项组自然出现。
  void _ensureJsSearchOptions() {
    final source = _source;
    const jsPrefix = 'custom_js_';
    if (source == null || !source.key.startsWith(jsPrefix)) return;
    final jsKey = source.key.substring(jsPrefix.length);
    // 索引里已有声明 → `jsOptionGroupsOf` 直接能读到，不必建引擎。
    if (ComicSource.jsOptionGroupsOf(jsKey).isNotEmpty) return;
    unawaited(ComicSource.probeJsOptionGroups(jsKey));
  }

  void _changeSource(ComicSource source) {
    setState(() {
      _source = source;
      _suggestions = [];
    });
    // 放到 setState 之后：先让目标 chip 的选中态立刻响应，再做可能耗时的探测。
    _ensureJsSearchOptions();
  }
  Future<void> _favoriteQuery(String raw) async {
    if (raw.trim().isEmpty) {
      _message('纯筛选没有非空搜索词，无法收藏');
      return;
    }
    var selected = _source;
    final target = await showDialog<ComicSource>(
        context: context,
        builder: (c) => StatefulBuilder(
            builder: (c, setDialog) => AlertDialog(
                    title: const Text('收藏搜索词到指定源'),
                    scrollable: true,
                    content: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text(raw),
                      DropdownButton<ComicSource>(
                          isExpanded: true,
                          value: selected,
                          items: [
                            for (final source in _logic.searchableSources)
                              DropdownMenuItem(
                                  value: source, child: Text(source.name))
                          ],
                          onChanged: (v) => setDialog(() => selected = v))
                    ]),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(c),
                          child: const Text('取消')),
                      FilledButton(
                          onPressed: selected == null
                              ? null
                              : () => Navigator.pop(c, selected),
                          child: const Text('收藏'))
                    ])));
    if (target == null) return;
    try {
      final added = await QueryCollections.addFavorite(target.key, raw);
      if (mounted) {
        showOperationFeedback(context, added ? '已收藏搜索词' : '此搜索词已收藏',
            kind: OperationFeedbackKind.tag,
            status: added
                ? OperationFeedbackStatus.success
                : OperationFeedbackStatus.existing);
      }
    } catch (_) {
      if (mounted) _message('收藏保存失败，请重试');
    }
  }

  Future<void> _historyMenu(String raw) async {
    final choice = await showModalBottomSheet<String>(
        context: context,
        useSafeArea: true,
        builder: (c) => SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
              ListTile(title: Text(raw)),
              ListTile(
                  title: const Text('收藏到指定源'),
                  leading: const Icon(Icons.bookmark_add_outlined),
                  onTap: () => Navigator.pop(c, 'favorite')),
              ListTile(
                  title: const Text('删除此条历史'),
                  leading: const Icon(Icons.delete_outline),
                  onTap: () => Navigator.pop(c, 'delete'))
            ])));
    if (choice == 'favorite') {
      await _favoriteQuery(raw);
    } else if (choice == 'delete') {
      await _deleteHistory(raw);
    }
  }

  Future<void> _deleteFavorite([String? raw]) async {
    final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
                title: Text(raw == null ? '清空查询收藏？' : '删除此查询收藏？'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(c, false),
                      child: const Text('取消')),
                  FilledButton(
                      onPressed: () => Navigator.pop(c, true),
                      child: const Text('删除'))
                ]));
    if (ok != true) return;
    try {
      await QueryCollections.removeFavorite(raw);
    } catch (_) {
      if (mounted) _message('删除保存失败，请重试');
    }
  }

  Future<void> _replay(FavoriteQuery favorite) async {
    final source = favorite.source;
    if (source == null) {
      _message('收藏所属源尚未安装或已不可用');
      return;
    }
    if (!source.isListed) {
      _message('该来源已隐藏，请先在设置中开启 R18 内置源');
      return;
    }
    if (!source.isEnabled) {
      _message('收藏所属源已停用，请在漫画源设置中启用');
      return;
    }
    if (source.searchPageData == null) {
      _message('收藏所属源不支持搜索');
      return;
    }
    if (source.requiresLogin && !source.isLoggedIn) {
      _message('请先登录收藏所属源');
      await _openAccounts();
      return;
    }
    setState(() {
      _source = source;
      _drafts[source.key] =
          _logic.initialQuery(source, keyword: favorite.rawQuery);
      _keywordController.text = favorite.rawQuery;
    });
    await _search();
  }

  Future<void> _deleteHistory([String? keyword]) async {
    final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
                title: Text(keyword == null ? '清空搜索历史？' : '删除此条搜索历史？'),
                content: keyword == null ? null : Text(keyword),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: const Text('取消')),
                  FilledButton(
                      onPressed: () => Navigator.pop(context, true),
                      child: const Text('删除'))
                ]));
    if (confirmed != true) return;
    try {
      if (keyword == null) {
        await _logic.clearSearchHistory();
      } else {
        await _logic.removeSearchHistory(keyword);
      }
    } catch (_) {
      if (mounted) _message('保存失败，历史未删除，请重试');
    }
  }

  /// 点击建议条目：把搜索框最后一个词段替换为 `namespace:key `（末尾加空格）。
  void _onSuggestionTap(_TagSug sug) {
    final value = _keywordController.value;
    final cursor =
        value.selection.isValid ? value.selection.start : value.text.length;
    final before = value.text.substring(0, cursor);
    var start = before.lastIndexOf(RegExp(r'\s')) + 1;
    var end = cursor;
    while (
        end < value.text.length && !RegExp(r'\s').hasMatch(value.text[end])) {
      end++;
    }
    if (value.selection.isValid && !value.selection.isCollapsed) {
      start = value.selection.start;
      end = value.selection.end;
    }
    final replacement = _source?.key == 'ehentai'
        ? '${sug.namespace}:"${sug.key}\$" '
        : '${sug.key} ';
    final text = value.text.replaceRange(start, end, replacement);
    _keywordController.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: start + replacement.length));
  }

  Future<void> _openSources() async {
    await Navigator.of(context).push(AppPageRoute(
        builder: (_) => Scaffold(
            appBar: AppBar(title: const Text('漫画源管理')),
            body: const SafeArea(child: ComicSourcesSettings()))));
    if (mounted) setState(() {});
  }

  Future<void> _openAccounts() async {
    await showAccountsPage(context);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final sources = _logic.searchableSources;
    final loggedInSources = _logic.loggedInSearchableSources;

    // 源失效兜底：切换 R18 可见性后当前源可能被隐藏，回退到可见默认源。
    _ensureAvailableSource();
    final showSuggestions = _suggestions.isNotEmpty &&
        _keywordController.text.isNotEmpty &&
        !_keywordController.text.endsWith(' ');

    final inputHeight =
        (MediaQuery.textScalerOf(context).scale(20) + 24).clamp(56.0, 112.0);
    return Scaffold(
      appBar: AppBar(
          toolbarHeight: inputHeight,
          leading: const BackButton(),
          titleSpacing: 0,
          title: _SearchInput(
              height: inputHeight - 8,
              keywordController: _keywordController,
              onSearch: _search)),
      floatingActionButton: ValueListenableBuilder<TextEditingValue>(
          valueListenable: _keywordController,
          builder: (context, value, _) =>
              Row(mainAxisSize: MainAxisSize.min, children: [
                if (value.text.isNotEmpty) ...[
                  FloatingActionButton(
                      key: const ValueKey('online-search-clear'),
                      heroTag: 'online-search-clear',
                      tooltip: '清除输入',
                      backgroundColor:
                          Theme.of(context).colorScheme.surfaceContainerHighest,
                      foregroundColor:
                          Theme.of(context).colorScheme.onSurfaceVariant,
                      onPressed: _keywordController.clear,
                      child: const Icon(Icons.close)),
                  const SizedBox(width: 12),
                ],
                FloatingActionButton(
                    key: const ValueKey('online-search-submit'),
                    tooltip: '搜索',
                    onPressed: _search,
                    child: const Icon(Icons.search)),
              ])),
      body: sources.isEmpty
          ? Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Text('暂无可搜索的在线源'),
              TextButton(onPressed: _openSources, child: const Text('管理漫画源'))
            ]))
          : loggedInSources.isEmpty
              ? _NoLoggedInSourceView(onOpenAccounts: _openAccounts)
              : showSuggestions
                  ? _SuggestionListView(
                      suggestions: _suggestions,
                      onTap: _onSuggestionTap,
                      onClose: () => setState(() => _suggestions = []),
                    )
                  : _SearchConfigContent(
                      source: _source,
                      query: _source == null ? null : _draft,
                      showAllHistory: _showAllHistory,
                      onShowAllHistory: () =>
                          setState(() => _showAllHistory = !_showAllHistory),
                      loggedInSources: loggedInSources,
                      history: _logic.searchHistory,
                      keywordController: _keywordController,
                      onChangeSource: _changeSource,
                      onChangeQuery: (v) =>
                          setState(() => _drafts[v.sourceKey] = v),
                      onDeleteHistory: _deleteHistory,
                      onHistoryMenu: _historyMenu,
                      onDeleteFavorite: _deleteFavorite,
                      onReplayFavorite: _replay,
                      onOpenAccounts: _openAccounts,
                      onSelectHistory: (kw) {
                        _keywordController.text = kw;
                        _search();
                      },
                    ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
//  顶部输入与配置列表中的 ID 直跳提示
// ─────────────────────────────────────────────────────────────────────────────

class _SearchInput extends StatelessWidget {
  const _SearchInput({
    required this.height,
    required this.keywordController,
    required this.onSearch,
  });

  final TextEditingController keywordController;
  final VoidCallback onSearch;
  final double height;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      height: height,
      margin: const EdgeInsets.only(right: 12),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(26),
      ),
      child: TextField(
        key: const ValueKey('online-search-input'),
        controller: keywordController,
        textInputAction: TextInputAction.search,
        onSubmitted: (_) => onSearch(),
        decoration: InputDecoration(
          hintText: '在线搜索 · 关键词或ID',
          border: InputBorder.none,
          contentPadding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
          suffixIcon: IconButton(
            icon: const Icon(Icons.travel_explore),
            onPressed: onSearch,
            tooltip: '搜索',
          ),
        ),
      ),
    );
  }
}

class _IdNavigationHints extends StatelessWidget {
  const _IdNavigationHints({required this.keywordController});
  final TextEditingController keywordController;
  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<TextEditingValue>(
        valueListenable: keywordController,
        builder: (context, value, _) {
          final text = value.text.trim();
          if (text.isEmpty) return const SizedBox.shrink();
          final matches = <({ComicSource source, String cleanId})>[];
          var hasHiddenMatch = false;
          for (final s in ComicSource.availableSources) {
            if (s.idMatcher?.hasMatch(text) != true ||
                s.comicPageBuilder == null) {
              continue;
            }
            if (!s.isListed) {
              // 隐藏源不渲染可点击 chip（默认关闭时源名不应再出现在入口里），
              // 只在没有任何可见匹配时给一句通用提示，避免用户以为 ID 无效。
              hasHiddenMatch = true;
              continue;
            }
            matches.add((source: s, cleanId: _stripIdPrefix(text)));
          }
          if (matches.isEmpty) {
            return hasHiddenMatch
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      '该来源已隐藏，请先在设置中开启 R18 内置源',
                      style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.outline),
                    ),
                  )
                : const SizedBox.shrink();
          }
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final m in matches) ...[
                  ActionChip(
                    avatar: const Icon(Icons.open_in_new, size: 16),
                    label: Text('打开漫画: ${m.source.name}  ${m.cleanId}'),
                    onPressed: () {
                      // 与作者页入口共用同一个轻量适配器：两个入口消费的
                      // 是同一份输入（ID 直跳区的 cleanId）。
                      final page = m.source.comicPageBuilder!(
                        _IdBaseComic(m.cleanId),
                      );
                      Navigator.of(context)
                          .push(AppPageRoute(builder: (_) => page));
                    },
                  ),
                  // 「打开作者页」是对「打开漫画」的**增量**：只在源声明了
                  // authorPageBuilder 时追加，其它源（jm / nhentai / komiic /
                  // picacg / ehentai）的 chip 数量与显示条件完全不变。
                  //
                  // 为什么两个入口并排而不是二选一：纯数字无法区分"作品 id"
                  // 与"作者 uid"（Pixiv 两者都是数字），任何启发式猜测都必然
                  // 误判，所以把选择权交给用户——与"四个源并排"同一形态。
                  if (m.source.authorPageBuilder != null)
                    ActionChip(
                      // 图标与「打开漫画」区分开：那是"打开作品"，
                      // 这是"打开作者主页"，配上"人形"图标减少误点。
                      avatar: const Icon(Icons.person_outline, size: 16),
                      label: Text(
                        '打开作者页: ${m.source.name}  ${m.cleanId}',
                      ),
                      onPressed: () {
                        final page = m.source.authorPageBuilder!(
                          _IdBaseComic(m.cleanId),
                        );
                        Navigator.of(context)
                            .push(AppPageRoute(builder: (_) => page));
                      },
                    ),
                ],
              ],
            ),
          );
        },
      );
}

// ─────────────────────────────────────────────────────────────────────────────
//  _SearchConfigContent — 配置内容区（源/排序/历史）
// ─────────────────────────────────────────────────────────────────────────────

class _SearchConfigContent extends StatelessWidget {
  const _SearchConfigContent(
      {required this.source,
      required this.query,
      required this.loggedInSources,
      required this.history,
      required this.keywordController,
      required this.onChangeSource,
      required this.onChangeQuery,
      required this.onDeleteHistory,
      required this.onOpenAccounts,
      required this.onSelectHistory,
      required this.showAllHistory,
      required this.onShowAllHistory,
      required this.onHistoryMenu,
      required this.onDeleteFavorite,
      required this.onReplayFavorite});
  final ValueChanged<String> onHistoryMenu;
  final void Function([String? raw]) onDeleteFavorite;
  final ValueChanged<FavoriteQuery> onReplayFavorite;
  final ComicSource? source;
  final SearchQuery? query;
  final List<ComicSource> loggedInSources;
  final List<String> history;
  final TextEditingController keywordController;
  final ValueChanged<ComicSource> onChangeSource;
  final ValueChanged<SearchQuery> onChangeQuery;
  final void Function([String? keyword]) onDeleteHistory;
  final VoidCallback onOpenAccounts, onShowAllHistory;
  final ValueChanged<String> onSelectHistory;
  final bool showAllHistory;
  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    // 查询收藏列表与「全部查询收藏」弹窗共用同一份可见性过滤，
    // 防止隐藏源从收藏入口被回放，也保证两处条目数量一致。
    final visibleFavorites = QueryCollections.favorites
        .where(_isFavoriteVisible)
        .toList(growable: false);
    return ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 104),
        children: [
          _IdNavigationHints(keywordController: keywordController),
          Row(children: [
            const Expanded(child: Text('目标')),
            TextButton.icon(
                onPressed: onOpenAccounts,
                icon: const Icon(Icons.account_circle_outlined),
                label: const Text('账号')),
            // venera 搜索页的齿轮（`buildSearchTarget` 的 `ListTile` trailing）：
            // 打开「搜索源管理」，选择哪些源出现在下面的目标列表里。
            IconButton(
                tooltip: '搜索源管理',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.settings_outlined),
                onPressed: () => Navigator.of(context).push(
                    AppPageRoute(builder: (_) => const SearchSourcesSettingsPage()))),
          ]),
          Wrap(spacing: 8, runSpacing: 0, children: [
            for (final s in loggedInSources)
              OptionChip(
                  key: ValueKey(('target-source', s.key)),
                  label: s.name,
                  selected: source?.key == s.key,
                  onTap: () => onChangeSource(s))
          ]),
          const SizedBox(height: 12),
          Builder(builder: (context) {
            final options = source == null || query == null
                ? const SizedBox.shrink()
                : SearchOptionsForm(
                    key: ValueKey(source!.key),
                    data: source!.searchPageData!,
                    query: query!,
                    onChanged: onChangeQuery);
            // AnimatedSize with a zero duration can mark its render object
            // dirty from inside performLayout on Flutter desktop. Reduced
            // motion therefore swaps the subtree immediately instead of
            // constructing an animation whose duration is zero.
            return reduced
                ? options
                : AnimatedSize(
                    duration: const Duration(milliseconds: 200),
                    alignment: Alignment.topLeft,
                    child: options);
          }),
          const SizedBox(height: 24),
          if (history.isNotEmpty) ...[
            Row(children: [
              const Expanded(child: Text('历史搜索')),
              TextButton.icon(
                  onPressed: () => onDeleteHistory(),
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('清除'))
            ]),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final kw in history.take(showAllHistory ? 40 : 9))
                _HistoryQueryChip(
                    key: ValueKey(('search-history', kw)),
                    keyword: kw,
                    onSearch: () => onSelectHistory(kw),
                    onMenu: () => onHistoryMenu(kw))
            ]),
            if (history.length > 9)
              TextButton(
                  onPressed: onShowAllHistory,
                  child: Text(showAllHistory ? '收起历史' : '查看更多'))
          ],
          const SizedBox(height: 16),
          Row(children: [
            const Expanded(child: Text('收藏 · 标签与搜索词')),
            TextButton(
                onPressed: () => onDeleteFavorite(), child: const Text('清空'))
          ]),
          for (final favorite in visibleFavorites.take(12))
            ListTile(
                key: ValueKey(('search-favorite', favorite.storedValue)),
                title: Text(
                    FavoriteQueryDisplayOrder.fromSettings(appdata.settings)
                        .format(favorite)),
                subtitle:
                    favorite.source == null ? const Text('收藏所属源不可用') : null,
                onTap: () => onReplayFavorite(favorite),
                onLongPress: () => onDeleteFavorite(favorite.storedValue),
                trailing: IconButton(
                    tooltip: '删除查询收藏',
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => onDeleteFavorite(favorite.storedValue))),
          if (visibleFavorites.length > 12)
            TextButton(
                onPressed: () => showDialog<void>(
                    context: context,
                    builder: (c) => AlertDialog(
                        title: const Text('全部查询收藏'),
                        content: SizedBox(
                            width: 480,
                            height: 420,
                            child: ListView.builder(
                                itemCount: visibleFavorites.length,
                                itemBuilder: (c, i) {
                                  final f = visibleFavorites[i];
                                  return ListTile(
                                      key: ValueKey(
                                          ('search-favorite', f.storedValue)),
                                      title: Text(FavoriteQueryDisplayOrder
                                              .fromSettings(appdata.settings)
                                          .format(f)),
                                      subtitle: f.source == null
                                          ? const Text('收藏所属源不可用')
                                          : null,
                                      onTap: () {
                                        Navigator.pop(c);
                                        onReplayFavorite(f);
                                      },
                                      trailing: IconButton(
                                          icon:
                                              const Icon(Icons.delete_outline),
                                          onPressed: () {
                                            Navigator.pop(c);
                                            onDeleteFavorite(f.storedValue);
                                          }));
                                })))),
                child: const Text('管理全部收藏'))
        ]);
  }
}

class _HistoryQueryChip extends StatelessWidget {
  const _HistoryQueryChip(
      {super.key,
      required this.keyword,
      required this.onSearch,
      required this.onMenu});
  final String keyword;
  final VoidCallback onSearch, onMenu;
  @override
  Widget build(BuildContext context) => ConstrainedBox(
      constraints: BoxConstraints(
          minHeight: 48, maxWidth: MediaQuery.sizeOf(context).width - 40),
      child: Material(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(16),
          child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.f10, shift: true):
                    onMenu,
                const SingleActivator(LogicalKeyboardKey.contextMenu): onMenu,
              },
              child: Focus(
                  child: Semantics(
                      button: true,
                      label: keyword,
                      onLongPress: onMenu,
                      child: InkWell(
                          onTap: onSearch,
                          onLongPress: onMenu,
                          onSecondaryTap: onMenu,
                          borderRadius: BorderRadius.circular(16),
                          child: Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 12, vertical: 12),
                              child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Flexible(
                                        child: Text(keyword,
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis)),
                                  ]))))))));
}

// ─────────────────────────────────────────────────────────────────────────────
//  _SuggestionListView — 建议列表（占内容区，搜索框仍可见）
// ─────────────────────────────────────────────────────────────────────────────

class _SuggestionListView extends StatelessWidget {
  const _SuggestionListView({
    required this.suggestions,
    required this.onTap,
    required this.onClose,
  });

  final List<_TagSug> suggestions;
  final void Function(_TagSug) onTap;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Column(
      children: [
        SizedBox(
          height: 36,
          child: Row(
            children: [
              const SizedBox(width: 20),
              Text('建议',
                  style: Theme.of(context)
                      .textTheme
                      .labelLarge
                      ?.copyWith(color: colorScheme.onSurfaceVariant)),
              const Spacer(),
              IconButton(
                icon: const Icon(Icons.close, size: 18),
                onPressed: onClose,
                tooltip: '关闭建议',
              ),
              const SizedBox(width: 8),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(vertical: 4),
            itemCount: suggestions.length,
            itemBuilder: (context, index) {
              final sug = suggestions[index];
              return ListTile(
                title: Text(sug.key),
                subtitle: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (sug.cn.isNotEmpty && sug.cn != sug.key)
                      Text(sug.cn,
                          style: TextStyle(
                              fontSize: 12,
                              color: colorScheme.onSurfaceVariant)),
                    Text(
                        '${sug.namespace} · ${tagTranslateCategory(sug.namespace)}',
                        style: TextStyle(
                            fontSize: 11,
                            color: colorScheme.outline.withValues(alpha: 0.7))),
                  ],
                ),
                onTap: () => onTap(sug),
              );
            },
          ),
        ),
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
//  _NoLoggedInSourceView
// ─────────────────────────────────────────────────────────────────────────────

class _NoLoggedInSourceView extends StatelessWidget {
  const _NoLoggedInSourceView({required this.onOpenAccounts});

  final VoidCallback onOpenAccounts;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.login, size: 56),
            const SizedBox(height: 12),
            Text('请先登录在线源', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: onOpenAccounts,
              icon: const Icon(Icons.account_circle_outlined),
              label: const Text('去登录'),
            ),
          ],
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
//  _IdBaseComic — idMatcher 直跳用的轻量 BaseComic 适配器
// ─────────────────────────────────────────────────────────────────────────────

/// 仅用于 idMatcher 命中后的两个直跳入口
/// （[ComicSource.comicPageBuilder] 与 [ComicSource.authorPageBuilder]）：
/// 两个构造器都只读 [id]，其余字段填空即可 ——
/// 这也正是"两个入口消费同一份输入"的体现。
class _IdBaseComic extends BaseComic {
  const _IdBaseComic(this.id);

  @override
  final String id;
  @override
  String get title => '';
  @override
  String get subTitle => '';
  @override
  String get cover => '';
  @override
  List<String> get tags => const [];
  @override
  String get description => '';
  @override
  Map<String, dynamic> toJson() => {'kind': '_id', 'id': id};
}
