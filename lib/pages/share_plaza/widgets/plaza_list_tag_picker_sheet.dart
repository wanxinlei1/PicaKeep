/// 编辑器「清单标签」的选择面板。
///
/// 以固定词表为主（分组 chips）；每个分组标题行的「添加」会把焦点送到搜索框，
/// 搜索标签库建议后点「添加」即可把词表外的标签归入该分组（登记到词表，
/// 参与后续筛选）。最多 [kPlazaListTagLimit] 个、主题最多 [kPlazaThemeTagLimit] 个。
/// 条目自己的「自定义标签」是另一层，不在这个面板里处理。
library;

import 'package:flutter/material.dart';

import '../plaza_discovery.dart';
import '../plaza_tag_suggestions.dart';
import '../tokens.dart';

Future<List<String>?> showPlazaListTagPickerSheet(
  BuildContext context, {
  required List<String> selected,
}) {
  return showModalBottomSheet<List<String>>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (BuildContext sheetContext) =>
        _PlazaListTagPickerSheet(initialSelected: selected),
  );
}

class _PlazaListTagPickerSheet extends StatefulWidget {
  const _PlazaListTagPickerSheet({required this.initialSelected});

  final List<String> initialSelected;

  @override
  State<_PlazaListTagPickerSheet> createState() =>
      _PlazaListTagPickerSheetState();
}

class _PlazaListTagPickerSheetState extends State<_PlazaListTagPickerSheet> {
  static const List<PlazaTagGroup> _themeGroupOrder = <PlazaTagGroup>[
    PlazaTagGroup.xp,
    PlazaTagGroup.custom,
    PlazaTagGroup.author,
    PlazaTagGroup.theme,
    PlazaTagGroup.format,
    PlazaTagGroup.event,
  ];
  static const List<PlazaTagGroup> _descriptiveGroupOrder = <PlazaTagGroup>[
    PlazaTagGroup.mood,
    PlazaTagGroup.scene,
  ];

  late final List<String> _selected;
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final ScrollController _tagListController = ScrollController();
  String _query = '';
  String? _hint;

  // 搜索添加：点某个分组的「添加」→ 焦点到搜索框 → 从标签库建议里点添加。
  PlazaTagGroup? _searchTarget;
  String? _addNotice;
  final Map<String, PlazaTagGroup> _stagedTagGroups = <String, PlazaTagGroup>{};

  @override
  void initState() {
    super.initState();
    _selected = <String>[
      for (final String tag in widget.initialSelected)
        if (kPlazaTagNames.contains(tag)) tag,
    ];
  }

  @override
  void dispose() {
    _searchController.dispose();
    _searchFocus.dispose();
    _tagListController.dispose();
    super.dispose();
  }

  bool _isThemeTag(String tag) {
    if (isPlazaThemeTag(tag)) return true;
    return _stagedTagGroups[tag]?.isThemeGroup ?? false;
  }

  int get _themeCount => _selected.where(_isThemeTag).length;

  void _toggle(String tag) {
    if (_selected.contains(tag)) {
      setState(() {
        _selected.remove(tag);
        _hint = null;
        _addNotice = null;
      });
      return;
    }
    if (_selected.length >= kPlazaListTagLimit) {
      setState(
        () => _hint = '最多选 $kPlazaListTagLimit 个清单标签；先取消一个再选。',
      );
      return;
    }
    if (_isThemeTag(tag) && _themeCount >= kPlazaThemeTagLimit) {
      setState(
        () => _hint =
            '主题标签最多选 $kPlazaThemeTagLimit 个；描述标签可补到总数 $kPlazaListTagLimit。',
      );
      return;
    }
    setState(() {
      _selected.add(tag);
      _hint = null;
      _addNotice = null;
    });
  }

  void _beginSearchAdd(PlazaTagGroup group) {
    setState(() {
      _searchTarget = group;
      _addNotice = null;
      _hint = null;
    });
    _searchFocus.requestFocus();
    if (_tagListController.hasClients) {
      _tagListController.animateTo(
        0,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _clearSearchTarget() {
    setState(() {
      _searchTarget = null;
      _addNotice = null;
      _hint = null;
    });
    _searchFocus.unfocus();
  }

  static final RegExp _eventNumberPattern = RegExp(r'^[Cc]?(\d{1,3})$');
  static const String _eventNumberHint = 'Comiket 场次请输入 1–300 的数字';

  int? _parseEventNumber(String raw) {
    final RegExpMatch? match = _eventNumberPattern.firstMatch(raw.trim());
    if (match == null) return null;
    final int value = int.parse(match.group(1)!);
    if (value < 1 || value > 300) return null;
    return value;
  }

  void _handleSearchChanged(String value) {
    final bool isEventTarget = _searchTarget == PlazaTagGroup.event;
    final bool invalidEventNumber = isEventTarget &&
        value.trim().isNotEmpty &&
        _parseEventNumber(value) == null;
    setState(() {
      _query = value;
      _addNotice = null;
      if (invalidEventNumber) {
        _hint = _eventNumberHint;
      } else if (isEventTarget && _hint == _eventNumberHint) {
        _hint = null;
      }
    });
    // 搜索时回到列表顶部，保证标签库建议在视口里。
    if (_searchTarget != null && _tagListController.hasClients) {
      _tagListController.jumpTo(0);
    }
  }

  void _addSuggestion(PlazaTagSuggestion suggestion) {
    final PlazaTagGroup? target = _searchTarget;
    if (target == null || _selected.contains(suggestion.name)) return;
    if (_selected.length >= kPlazaListTagLimit) {
      setState(
        () => _hint = '最多选 $kPlazaListTagLimit 个清单标签；先取消一个再选。',
      );
      return;
    }
    if (target.isThemeGroup && _themeCount >= kPlazaThemeTagLimit) {
      setState(
        () => _hint =
            '主题标签最多选 $kPlazaThemeTagLimit 个；描述标签可补到总数 $kPlazaListTagLimit。',
      );
      return;
    }
    setState(() {
      _stagedTagGroups[suggestion.name] = target;
      _selected.add(suggestion.name);
      _hint = null;
      _addNotice = suggestion.name;
    });
  }

  void _finish() {
    for (final MapEntry<String, PlazaTagGroup> entry
        in _stagedTagGroups.entries) {
      if (_selected.contains(entry.key) &&
          !kPlazaTagNames.contains(entry.key)) {
        registerPlazaTag(PlazaTag(entry.key, entry.value));
      }
    }
    Navigator.of(context).pop(List<String>.of(_selected));
  }

  /// 按搜索词过滤分组，生成「主题区 / 描述区」内部的分组块。
  List<Widget> _visibleGroupBlocks({
    required BuildContext context,
    required ColorScheme cs,
    required String normalizedQuery,
    required Iterable<PlazaTagGroup> groups,
  }) {
    final List<Widget> blocks = <Widget>[];
    for (final PlazaTagGroup group in groups) {
      final List<String> fixedTags = <String>[
        for (final String tag in plazaTagNamesInGroup(group))
          if (normalizedQuery.isEmpty ||
              tag.toLowerCase().contains(normalizedQuery))
            tag,
      ];
      final List<String> tags = <String>[
        ...fixedTags,
        for (final MapEntry<String, PlazaTagGroup> entry
            in _stagedTagGroups.entries)
          if (entry.value == group &&
              !fixedTags.contains(entry.key) &&
              (_selected.contains(entry.key) ||
                  normalizedQuery.isEmpty ||
                  entry.key.toLowerCase().contains(normalizedQuery)))
            entry.key,
      ];
      final bool forceGuide =
          (group == PlazaTagGroup.custom || group == PlazaTagGroup.author) &&
              (normalizedQuery.isEmpty || _searchTarget == group);
      if (tags.isEmpty && !forceGuide) continue;
      blocks.add(
        _TagGroupBlock(
          group: group,
          tags: tags,
          selected: _selected,
          onToggle: _toggle,
          searchTarget: _searchTarget,
          onSearchAdd: _beginSearchAdd,
        ),
      );
    }
    return blocks;
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String normalizedQuery = _query.trim().toLowerCase();
    final int themeCount = _themeCount;
    final PlazaTagGroup? searchTarget = _searchTarget;
    final String trimmedQuery = _query.trim();
    final int? eventNumber = _parseEventNumber(trimmedQuery);
    final String? eventTag = eventNumber == null ? null : 'C$eventNumber';
    final List<PlazaTagSuggestion> suggestions = searchTarget == null
        ? const <PlazaTagSuggestion>[]
        : searchTarget == PlazaTagGroup.author
            ? (trimmedQuery.isEmpty ||
                    kPlazaTagNames.contains(trimmedQuery) ||
                    _selected.contains(trimmedQuery)
                ? const <PlazaTagSuggestion>[]
                : <PlazaTagSuggestion>[
                    PlazaTagSuggestion(
                      name: trimmedQuery,
                      source: trimmedQuery,
                      namespace: 'author',
                    ),
                  ])
            : searchTarget == PlazaTagGroup.event
                ? (eventTag == null ||
                        kPlazaTagNames.contains(eventTag) ||
                        _selected.contains(eventTag)
                    ? const <PlazaTagSuggestion>[]
                    : <PlazaTagSuggestion>[
                        PlazaTagSuggestion(
                          name: eventTag,
                          source: eventTag,
                          namespace: 'event',
                        ),
                      ])
                : <PlazaTagSuggestion>[
                    for (final PlazaTagSuggestion suggestion
                        in searchPlazaTagSuggestions(normalizedQuery))
                      if (!kPlazaTagNames.contains(suggestion.name) &&
                          !_selected.contains(suggestion.name))
                        suggestion,
                  ];
    final List<Widget> themeGroups = _visibleGroupBlocks(
      context: context,
      cs: cs,
      normalizedQuery: normalizedQuery,
      groups: _themeGroupOrder,
    );
    final List<Widget> descriptiveGroups = _visibleGroupBlocks(
      context: context,
      cs: cs,
      normalizedQuery: normalizedQuery,
      groups: _descriptiveGroupOrder,
    );
    final bool noVisibleTags =
        themeGroups.isEmpty && descriptiveGroups.isEmpty && suggestions.isEmpty;

    return FractionallySizedBox(
      heightFactor: 0.86,
      child: Container(
        key: const ValueKey<String>('plaza-list-tag-sheet'),
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        ),
        clipBehavior: Clip.antiAlias,
        child: SafeArea(
          top: false,
          child: Column(
            children: <Widget>[
              const SizedBox(height: 8),
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: cs.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 6, 0),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        '选择清单标签',
                        style: PlazaType.pageTitle(context).copyWith(
                          fontSize: 18,
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: Text(
                        '主题 $themeCount / $kPlazaThemeTagLimit · 共 ${_selected.length} / $kPlazaListTagLimit',
                        key: const ValueKey<String>(
                          'plaza-list-tag-sheet-count',
                        ),
                        style: PlazaType.meta(context).copyWith(fontSize: 12),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey<String>('plaza-list-tag-close'),
                      tooltip: '关闭清单标签选择',
                      onPressed: () => Navigator.of(context).pop(),
                      icon: Icon(
                        Icons.close_rounded,
                        color: cs.onSurface,
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: TextField(
                  key: const ValueKey<String>('plaza-list-tag-search'),
                  controller: _searchController,
                  focusNode: _searchFocus,
                  onChanged: _handleSearchChanged,
                  style: PlazaType.body(context).copyWith(fontSize: 14),
                  decoration: InputDecoration(
                    hintText: searchTarget == null
                        ? '搜固定词表'
                        : searchTarget == PlazaTagGroup.author
                            ? '输入心仪作者名'
                            : searchTarget == PlazaTagGroup.event
                                ? '输入场次数字（1–300）'
                                : '搜索标签库，添加到「${searchTarget.label}」',
                    prefixIcon: Icon(
                      Icons.search_rounded,
                      size: 20,
                      color: cs.onSurfaceVariant,
                    ),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 12,
                    ),
                    filled: true,
                    fillColor: cs.surfaceContainerLow,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide(color: cs.outlineVariant),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide(color: cs.outlineVariant),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide(color: cs.primary, width: 1.3),
                    ),
                  ),
                ),
              ),
              if (searchTarget != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(10, 2, 4, 2),
                    decoration: BoxDecoration(
                      color: cs.secondaryContainer.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: <Widget>[
                        Icon(
                          Icons.add_task_rounded,
                          size: 16,
                          color: cs.onSecondaryContainer,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _addNotice == null
                                ? (searchTarget == PlazaTagGroup.author
                                    ? '正在添加作者：输入作者名后点「添加」'
                                    : searchTarget == PlazaTagGroup.event
                                        ? '正在添加 Comiket 场次：输入 1–300 的数字'
                                        : '正在从标签库添加到「${searchTarget.label}」')
                                : (searchTarget == PlazaTagGroup.author
                                    ? '已添加作者「$_addNotice」'
                                    : searchTarget == PlazaTagGroup.event
                                        ? '已添加场次「$_addNotice」'
                                        : '已添加「$_addNotice」到「${searchTarget.label}」'),
                            key: const ValueKey<String>(
                              'plaza-list-tag-search-target',
                            ),
                            style: PlazaType.meta(
                              context,
                              color: cs.onSecondaryContainer,
                            ).copyWith(fontSize: 11.5, height: 1.35),
                          ),
                        ),
                        TextButton(
                          key: const ValueKey<String>(
                            'plaza-list-tag-search-target-clear',
                          ),
                          onPressed: _clearSearchTarget,
                          style: TextButton.styleFrom(
                            minimumSize: const Size(0, 32),
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          child: const Text(
                            '取消',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              if (_hint != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      _hint!,
                      key: const ValueKey<String>(
                        'plaza-list-tag-limit-hint',
                      ),
                      style: PlazaType.meta(
                        context,
                        color: cs.error,
                      ).copyWith(fontSize: 11.5),
                    ),
                  ),
                ),
              Expanded(
                child: ListView(
                  key: const ValueKey<String>('plaza-list-tag-list'),
                  controller: _tagListController,
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                  children: noVisibleTags
                      ? <Widget>[
                          Padding(
                            padding: const EdgeInsets.only(top: 28),
                            child: Text(
                              '固定词表里没有匹配“${_query.trim()}”的标签。',
                              textAlign: TextAlign.center,
                              style: PlazaType.body(
                                context,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ]
                      : <Widget>[
                          if (suggestions.isNotEmpty &&
                              searchTarget != null) ...<Widget>[
                            _TagSuggestionCard(
                              suggestions: suggestions,
                              targetGroup: searchTarget,
                              onAdd: _addSuggestion,
                            ),
                            const SizedBox(height: 14),
                          ],
                          if (themeGroups.isNotEmpty)
                            _TagSectionCard(
                              key: const ValueKey<String>(
                                'plaza-list-tag-theme-section',
                              ),
                              headerKey: const ValueKey<String>(
                                'plaza-list-tag-kind-theme',
                              ),
                              icon: Icons.sell_outlined,
                              title: '主题标签',
                              countLabel:
                                  '已选 $themeCount / $kPlazaThemeTagLimit',
                              subtitle: '用于筛选与匹配 · 最多 5 个，也计入总数 12 个',
                              children: themeGroups,
                            ),
                          if (themeGroups.isNotEmpty &&
                              descriptiveGroups.isNotEmpty)
                            const SizedBox(height: 14),
                          if (descriptiveGroups.isNotEmpty)
                            _TagSectionCard(
                              key: const ValueKey<String>(
                                'plaza-list-tag-descriptive-section',
                              ),
                              headerKey: const ValueKey<String>(
                                'plaza-list-tag-kind-descriptive',
                              ),
                              icon: Icons.style_outlined,
                              title: '描述标签',
                              countLabel:
                                  '共 ${_selected.length} / $kPlazaListTagLimit',
                              subtitle: '只作展示，不参与筛选 · 与主题合计最多 12 个',
                              children: descriptiveGroups,
                            ),
                        ],
                ),
              ),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: cs.surface,
                  border: Border(
                    top: BorderSide(color: cs.outlineVariant),
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: OutlinedButton(
                          key: const ValueKey<String>(
                            'plaza-list-tag-cancel',
                          ),
                          onPressed: () => Navigator.of(context).pop(),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(0, 48),
                          ),
                          child: const Text('取消'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: FilledButton(
                          key: const ValueKey<String>('plaza-list-tag-done'),
                          onPressed: _finish,
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(0, 48),
                          ),
                          child: Text(
                            '完成（${_selected.length} / $kPlazaListTagLimit）',
                          ),
                        ),
                      ),
                    ],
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

class _TagSectionCard extends StatelessWidget {
  const _TagSectionCard({
    super.key,
    required this.headerKey,
    required this.icon,
    required this.title,
    required this.countLabel,
    required this.subtitle,
    required this.children,
  });

  final Key headerKey;
  final IconData icon;
  final String title;
  final String countLabel;
  final String subtitle;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // 每个大类自己的标题条：名称 + 已选/上限 + 一句规则说明。
          Container(
            key: headerKey,
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 9),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              border: Border(
                bottom: BorderSide(
                  color: cs.outlineVariant.withValues(alpha: 0.75),
                ),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(icon, size: 17, color: cs.primary),
                    const SizedBox(width: 6),
                    Text(
                      title,
                      style: PlazaType.sectionTitle(context).copyWith(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: cs.secondaryContainer,
                        borderRadius: BorderRadius.circular(PlazaRadius.pill),
                      ),
                      child: Text(
                        countLabel,
                        style: PlazaType.meta(
                          context,
                          color: cs.onSecondaryContainer,
                          fontWeight: FontWeight.w600,
                        ).copyWith(fontSize: 11),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  style: PlazaType.meta(context).copyWith(
                    fontSize: 11.2,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
          ),
        ],
      ),
    );
  }
}

class _TagGroupBlock extends StatelessWidget {
  const _TagGroupBlock({
    required this.group,
    required this.tags,
    required this.selected,
    required this.onToggle,
    required this.searchTarget,
    required this.onSearchAdd,
  });

  final PlazaTagGroup group;
  final List<String> tags;
  final List<String> selected;
  final ValueChanged<String> onToggle;
  final PlazaTagGroup? searchTarget;
  final ValueChanged<PlazaTagGroup> onSearchAdd;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool isSearchTarget = searchTarget == group;
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(left: 2, bottom: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        group.label,
                        style: PlazaType.sectionTitle(
                          context,
                        ).copyWith(fontSize: 14.5),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        plazaTagGroupPrompt(group),
                        style: PlazaType.meta(context).copyWith(
                          fontSize: 11,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                TextButton.icon(
                  key: ValueKey<String>(
                    'plaza-list-tag-add-${group.name}',
                  ),
                  onPressed: () => onSearchAdd(group),
                  icon: Icon(
                    isSearchTarget ? Icons.search_rounded : Icons.add_rounded,
                    size: 15,
                  ),
                  label: const Text(
                    '添加',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    foregroundColor:
                        isSearchTarget ? cs.onPrimaryContainer : cs.primary,
                    backgroundColor:
                        isSearchTarget ? cs.primaryContainer : null,
                  ),
                ),
              ],
            ),
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              for (final String tag in tags)
                FilterChip(
                  key: ValueKey<String>('plaza-list-tag-option-$tag'),
                  label: Text(tag),
                  selected: selected.contains(tag),
                  showCheckmark: false,
                  onSelected: (_) => onToggle(tag),
                  labelStyle: PlazaType.body(context).copyWith(
                    fontSize: 13,
                    fontWeight: selected.contains(tag)
                        ? FontWeight.w700
                        : FontWeight.w500,
                    color: selected.contains(tag)
                        ? cs.onPrimaryContainer
                        : cs.onSurface,
                  ),
                  selectedColor: cs.primaryContainer,
                  backgroundColor: cs.surfaceContainerLow,
                  side: BorderSide(
                    color: selected.contains(tag)
                        ? cs.primary.withValues(alpha: 0.4)
                        : cs.outlineVariant,
                  ),
                  shape: const StadiumBorder(),
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  materialTapTargetSize: MaterialTapTargetSize.padded,
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _TagSuggestionCard extends StatelessWidget {
  const _TagSuggestionCard({
    required this.suggestions,
    required this.targetGroup,
    required this.onAdd,
  });

  final List<PlazaTagSuggestion> suggestions;
  final PlazaTagGroup targetGroup;
  final ValueChanged<PlazaTagSuggestion> onAdd;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey<String>('plaza-list-tag-suggestions'),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 9),
            decoration: BoxDecoration(
              color: cs.secondaryContainer.withValues(alpha: 0.55),
              border: Border(
                bottom: BorderSide(
                  color: cs.outlineVariant.withValues(alpha: 0.75),
                ),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(
                      targetGroup == PlazaTagGroup.author
                          ? Icons.person_add_alt_1_outlined
                          : targetGroup == PlazaTagGroup.event
                              ? Icons.event_outlined
                              : Icons.manage_search_rounded,
                      size: 18,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      targetGroup == PlazaTagGroup.author
                          ? '添加作者'
                          : targetGroup == PlazaTagGroup.event
                              ? '添加场次'
                              : '标签库建议',
                      style: PlazaType.sectionTitle(context).copyWith(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: cs.secondaryContainer,
                        borderRadius: BorderRadius.circular(PlazaRadius.pill),
                      ),
                      child: Text(
                        '→ ${targetGroup.label}',
                        style: PlazaType.meta(
                          context,
                          color: cs.onSecondaryContainer,
                          fontWeight: FontWeight.w600,
                        ).copyWith(fontSize: 11),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  targetGroup == PlazaTagGroup.author
                      ? '输入心仪作者名后点「添加」；留空等你自己填'
                      : targetGroup == PlazaTagGroup.event
                          ? '输入 1–300 的场次数字后点「添加」；如 110 → C110'
                          : '来自本地搜索同款 tag 表 · 点「添加」放入当前分组',
                  style: PlazaType.meta(context).copyWith(
                    fontSize: 11.2,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
          for (int i = 0; i < suggestions.length; i++) ...<Widget>[
            if (i > 0)
              Divider(
                height: 1,
                thickness: 0.7,
                indent: 12,
                endIndent: 12,
                color: cs.outlineVariant.withValues(alpha: 0.7),
              ),
            _buildSuggestionRow(context, cs, suggestions[i]),
          ],
        ],
      ),
    );
  }

  Widget _buildSuggestionRow(
    BuildContext context,
    ColorScheme cs,
    PlazaTagSuggestion suggestion,
  ) {
    return InkWell(
      key: ValueKey<String>('plaza-list-tag-suggestion-${suggestion.name}'),
      onTap: () => onAdd(suggestion),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Wrap(
                    spacing: 8,
                    runSpacing: 2,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      Text(
                        suggestion.source,
                        style: PlazaType.body(context).copyWith(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (suggestion.cn.isNotEmpty &&
                          suggestion.cn != suggestion.source)
                        Text(
                          suggestion.cn,
                          style: PlazaType.bodySmall(context).copyWith(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${suggestion.namespace} · '
                    '${plazaTagNamespaceLabel(suggestion.namespace)}',
                    style: PlazaType.meta(context).copyWith(fontSize: 11),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            TextButton(
              key: ValueKey<String>(
                'plaza-list-tag-suggestion-add-${suggestion.name}',
              ),
              onPressed: () => onAdd(suggestion),
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 36),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                foregroundColor: cs.primary,
              ),
              child: const Text(
                '添加',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
