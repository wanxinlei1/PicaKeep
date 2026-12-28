/// 手动指定作品页（89 §14.16）。
///
/// 用户确认的交互：先选来源（复用在线搜索页 `OptionChip` 的选源样式）→ 自动
/// 以条目名预填关键词（可改）→ 只在选中的来源搜索 → 点一条结果即回传选中，
/// 由管理页走既有的 `VeneraMatchRunner.manualMatch`；「作品 id 或链接」作为
/// 第二选择，页内切换。
library;

import 'package:flutter/material.dart';

import 'package:picakeep/components/option_chip.dart';
import 'package:picakeep/comic_source/comic_source.dart' show ComicSource;
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/network/base_comic.dart' show BaseComic;
import 'package:picakeep/network/res.dart' show Res;
import 'package:picakeep/pages/online_search/online_search_logic.dart'
    show OnlineSearchLogic;
import 'package:picakeep/tools/translations.dart';

/// 手动指定页的回传结果：来源 + 目标（作品 id / 链接 / 搜索结果 id）。
class VeneraManualMatchSelection {
  final String sourceKey;
  final String target;

  const VeneraManualMatchSelection({
    required this.sourceKey,
    required this.target,
  });
}

/// 手动搜索函数：只搜 [source] 一个源的第 1 页（测试注入）。
typedef VeneraManualMatchSearchFetcher = Future<Res<List<BaseComic>>> Function(
  ComicSource source,
  String keyword,
);

/// 打开「手动指定」页；取消 / 返回返回 null。
Future<VeneraManualMatchSelection?> showVeneraManualMatchPage(
  BuildContext context, {
  required String directoryName,
  required List<ComicSource> sources,
  VeneraManualMatchSearchFetcher? searchFetcher,
}) {
  return Navigator.of(context).push<VeneraManualMatchSelection>(
    AppPageRoute<VeneraManualMatchSelection>(
      builder: (_) => VeneraMatchManualSpecifyPage(
        directoryName: directoryName,
        sources: sources,
        searchFetcher: searchFetcher,
      ),
    ),
  );
}

/// 页内两种指定方式：按名称搜索（默认）/ 按 id 或链接。
enum VeneraManualMatchMode { name, target }

/// 「手动指定」独立页面。
class VeneraMatchManualSpecifyPage extends StatefulWidget {
  const VeneraMatchManualSpecifyPage({
    super.key,
    required this.directoryName,
    required this.sources,
    this.searchFetcher,
  });

  /// 条目的目录名：自动预填为搜索关键词。
  final String directoryName;

  /// 可指定的来源（管理页已过滤声明式源并按显示名排序）。
  final List<ComicSource> sources;

  /// 测试注入的搜索函数；为空走在线搜索同一套 `SearchPageData.openSession`。
  final VeneraManualMatchSearchFetcher? searchFetcher;

  @override
  State<VeneraMatchManualSpecifyPage> createState() =>
      _VeneraMatchManualSpecifyPageState();
}

class _VeneraMatchManualSpecifyPageState
    extends State<VeneraMatchManualSpecifyPage> {
  late final TextEditingController _keyword =
      TextEditingController(text: widget.directoryName);
  final TextEditingController _target = TextEditingController();

  VeneraManualMatchMode _mode = VeneraManualMatchMode.name;
  String? _selectedKey;
  String? _error;
  bool _searching = false;
  List<BaseComic>? _results;
  String? _searchedKeyword;
  int _searchGeneration = 0;

  @override
  void initState() {
    super.initState();
    // 只有一个候选源时直接选中并自动按条目名搜一次；多源时等用户先选来源。
    if (widget.sources.length == 1) {
      _selectedKey = widget.sources.first.key;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _search();
      });
    }
  }

  @override
  void dispose() {
    _keyword.dispose();
    _target.dispose();
    super.dispose();
  }

  ComicSource? get _selectedSource {
    final key = _selectedKey;
    if (key == null) return null;
    for (final source in widget.sources) {
      if (source.key == key) return source;
    }
    return null;
  }

  /// 按名称搜索的前置条件：不支持搜索 / 需要登录却没登录 → 可读原因。
  String? _searchBlockedReason(ComicSource source) {
    if (source.searchPageData == null) {
      return '该来源不支持关键词搜索，请改用「按 id 或链接」'.tl;
    }
    if (source.requiresLogin && !source.isLoggedIn) {
      return '该来源需要登录后才能搜索，请先到「在线搜索 → 账号」登录，或改用「按 id 或链接」'
          .tl;
    }
    return null;
  }

  /// 选来源：立刻清掉上一个源的搜索结果；按名称模式下有词就自动搜。
  void _selectSource(ComicSource source) {
    if (_selectedKey == source.key) return;
    _searchGeneration++;
    setState(() {
      _selectedKey = source.key;
      _searching = false;
      _results = null;
      _searchedKeyword = null;
      _error = null;
    });
    if (_mode == VeneraManualMatchMode.name &&
        _keyword.text.trim().isNotEmpty) {
      _search();
    }
  }

  void _switchMode(VeneraManualMatchMode mode) {
    if (_mode == mode) return;
    setState(() {
      _mode = mode;
      _error = null;
    });
  }

  Future<void> _search() async {
    final source = _selectedSource;
    if (source == null) {
      setState(() {
        _error = '请先选择来源'.tl;
        _results = null;
      });
      return;
    }
    final blocked = _searchBlockedReason(source);
    if (blocked != null) {
      setState(() {
        _error = blocked;
        _results = null;
        _searching = false;
      });
      return;
    }
    final keyword = _keyword.text.trim();
    if (keyword.isEmpty) {
      setState(() {
        _error = '请输入要搜索的作品名'.tl;
        _results = null;
      });
      return;
    }
    final generation = ++_searchGeneration;
    setState(() {
      _searching = true;
      _error = null;
      _results = null;
      _searchedKeyword = keyword;
    });
    Res<List<BaseComic>>? res;
    String? failure;
    try {
      final fetcher = widget.searchFetcher ?? _defaultSearch;
      res = await fetcher(source, keyword);
    } catch (error) {
      failure = '$error';
    }
    if (!mounted || generation != _searchGeneration) return;
    setState(() {
      _searching = false;
      if (failure != null) {
        _error = '搜索失败：$failure'.tl;
        _results = null;
      } else if (res == null) {
        _error = '搜索失败，请重试'.tl;
        _results = null;
      } else if (res.error) {
        _error = res.errorMessageWithoutNull;
        _results = null;
      } else {
        _results = res.dataOrNull ?? const <BaseComic>[];
        _error = null;
      }
    });
  }

  /// 与在线搜索页同一套入口：`OnlineSearchLogic.prepare` + `openSession` 第 1 页。
  ///
  /// 只搜 [source] 一个源（不跨源并发）；多组选项的源由 `prepare` 归一化后交给
  /// `openSession`，与在线搜索结果页的发起方式一致。
  Future<Res<List<BaseComic>>> _defaultSearch(
    ComicSource source,
    String keyword,
  ) async {
    final data = source.searchPageData;
    if (data == null) {
      return const Res<List<BaseComic>>.error('该来源不支持关键词搜索');
    }
    try {
      final logic = OnlineSearchLogic();
      final query = logic.prepare(
        source,
        logic.initialQuery(source, keyword: keyword),
      );
      return await data.openSession(query)(1);
    } on FormatException catch (error) {
      return Res<List<BaseComic>>.error(error.message);
    } catch (error) {
      return Res<List<BaseComic>>.error('搜索失败：$error');
    }
  }

  /// 点一条搜索结果即回传选中，由管理页按既有 manualMatch 流程执行。
  void _selectResult(ComicSource source, BaseComic comic) {
    final target = comic.id.trim();
    if (target.isEmpty) {
      setState(() => _error = '这个结果没有可用的作品 id，请改用「按 id 或链接」'.tl);
      return;
    }
    Navigator.of(context).pop(
      VeneraManualMatchSelection(sourceKey: source.key, target: target),
    );
  }

  void _confirmTarget() {
    final source = _selectedSource;
    if (source == null) {
      setState(() => _error = '请选择来源'.tl);
      return;
    }
    final target = _target.text.trim();
    if (target.isEmpty) {
      setState(() => _error = '请输入作品 id 或链接'.tl);
      return;
    }
    Navigator.of(context).pop(
      VeneraManualMatchSelection(sourceKey: source.key, target: target),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final sources = widget.sources;
    final selected = _selectedSource;
    final blocked = _mode == VeneraManualMatchMode.name && selected != null
        ? _searchBlockedReason(selected)
        : null;
    return Scaffold(
      appBar: AppBar(title: Text('手动指定'.tl)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
          children: <Widget>[
            Text(
              '要指定的条目'.tl,
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              widget.directoryName,
              key: const ValueKey('venera-manual-entry-name'),
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 16),
            Text('1. 选择来源'.tl, style: theme.textTheme.titleSmall),
            const SizedBox(height: 4),
            if (sources.isEmpty)
              Text(
                '没有可用的来源，请先到「设置 → 漫画源」启用来源'.tl,
                key: const ValueKey('venera-manual-no-source'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              )
            else
              Wrap(
                spacing: 8,
                runSpacing: 0,
                children: <Widget>[
                  for (final source in sources)
                    OptionChip(
                      key: ValueKey('venera-manual-source-${source.key}'),
                      label: source.name,
                      selected: selected?.key == source.key,
                      onTap: () => _selectSource(source),
                    ),
                ],
              ),
            if (blocked != null && _error == null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  blocked,
                  key: const ValueKey('venera-manual-source-hint'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 0,
              children: <Widget>[
                OptionChip(
                  key: const ValueKey('venera-manual-mode-name'),
                  label: '按名称搜索'.tl,
                  selected: _mode == VeneraManualMatchMode.name,
                  onTap: () => _switchMode(VeneraManualMatchMode.name),
                ),
                OptionChip(
                  key: const ValueKey('venera-manual-mode-target'),
                  label: '按 id 或链接'.tl,
                  selected: _mode == VeneraManualMatchMode.target,
                  onTap: () => _switchMode(VeneraManualMatchMode.target),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (_mode == VeneraManualMatchMode.name)
              ..._buildNameSearchSection(theme)
            else
              ..._buildTargetSection(theme),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildNameSearchSection(ThemeData theme) {
    final results = _results;
    final selected = _selectedSource;
    return <Widget>[
      TextField(
        key: const ValueKey('venera-manual-keyword'),
        controller: _keyword,
        textInputAction: TextInputAction.search,
        onSubmitted: (_) => _search(),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        decoration: InputDecoration(
          labelText: '作品名或关键词'.tl,
          hintText: '输入作品名，搜到后点一条即选中'.tl,
          prefixIcon: const Icon(Icons.search, size: 18),
          isDense: true,
        ),
      ),
      const SizedBox(height: 8),
      Row(
        children: <Widget>[
          FilledButton.icon(
            key: const ValueKey('venera-manual-search'),
            onPressed: _searching ? null : _search,
            icon: const Icon(Icons.search, size: 18),
            label: Text('搜索'.tl),
          ),
          if (_searching) ...<Widget>[
            const SizedBox(width: 12),
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 8),
            Text(
              '正在搜索…'.tl,
              key: const ValueKey('venera-manual-searching'),
            ),
          ],
        ],
      ),
      if (_error != null)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            _error!,
            key: const ValueKey('venera-manual-error'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
        ),
      if (results != null && !_searching) ...<Widget>[
        const SizedBox(height: 12),
        Text(
          '在「${selected?.name ?? ''}」搜索「$_searchedKeyword」的结果（${results.length} 条）'
              .tl,
          key: const ValueKey('venera-manual-result-summary'),
          style: theme.textTheme.labelMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 4),
        if (results.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Text(
              '没有找到相关作品，换个关键词再试'.tl,
              key: const ValueKey('venera-manual-empty'),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          )
        else
          for (final comic in results) _buildResultTile(theme, comic),
      ],
    ];
  }

  Widget _buildResultTile(ThemeData theme, BaseComic comic) {
    final cover = comic.cover.trim();
    final title = comic.title.trim();
    final subTitle = comic.subTitle.trim();
    return ListTile(
      key: ValueKey('venera-manual-result-${comic.id}'),
      contentPadding: const EdgeInsets.symmetric(horizontal: 0, vertical: 2),
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: SizedBox(
          width: 44,
          height: 60,
          child: cover.isEmpty
              ? Container(
                  color: theme.colorScheme.surfaceContainerHighest,
                  child: Icon(
                    Icons.image_outlined,
                    size: 20,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                )
              : Image.network(
                  cover,
                  fit: BoxFit.cover,
                  errorBuilder: (context, error, stackTrace) => Container(
                    color: theme.colorScheme.surfaceContainerHighest,
                    child: Icon(
                      Icons.broken_image_outlined,
                      size: 20,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
        ),
      ),
      title: Text(
        title.isEmpty ? '（无标题）'.tl : title,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: subTitle.isEmpty
          ? null
          : Text(
              subTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
      trailing: const Icon(Icons.chevron_right, size: 20),
      onTap: () {
        final source = _selectedSource;
        if (source != null) _selectResult(source, comic);
      },
    );
  }

  List<Widget> _buildTargetSection(ThemeData theme) {
    return <Widget>[
      Text(
        '输入该来源的作品 id 或作品链接，直接按它匹配。'.tl,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
      const SizedBox(height: 8),
      TextField(
        key: const ValueKey('venera-manual-target'),
        controller: _target,
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _confirmTarget(),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        decoration: InputDecoration(
          labelText: '作品 id 或链接'.tl,
          isDense: true,
        ),
      ),
      if (_error != null)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            _error!,
            key: const ValueKey('venera-manual-error'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
        ),
      const SizedBox(height: 12),
      Row(
        children: <Widget>[
          FilledButton(
            key: const ValueKey('venera-manual-confirm'),
            onPressed: _confirmTarget,
            child: Text('确认指定'.tl),
          ),
        ],
      ),
    ];
  }
}
