/// 广场「画师」分区的画师选择底部 sheet（入口在「输入画师…」）。
///
/// 画师来自当前档位下、至少有一份清单含其可见作品的画师实体（条目作者字段，
/// 不是清单发布者）。列表支持
/// 按规范名 / 片假名 / 罗马音 / 别名搜索（示例别名见 [kPlazaAuthorAliases]）。
/// 选中一个作者后返回其规范名；取消返回 null。
library;

import 'package:flutter/material.dart';

import '../plaza_discovery.dart';
import '../tokens.dart';

Future<String?> showPlazaAuthorSheet(
  BuildContext context, {
  required String? selected,
  required List<PlazaAuthorChoice> authors,
  String title = '选择画师',
  bool autoFocusSearch = false,
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (BuildContext sheetContext) => _PlazaAuthorSheet(
      selected: selected,
      authors: authors,
      title: title,
      autoFocusSearch: autoFocusSearch,
    ),
  );
}

class _PlazaAuthorSheet extends StatefulWidget {
  const _PlazaAuthorSheet({
    required this.selected,
    required this.authors,
    required this.title,
    required this.autoFocusSearch,
  });

  final String? selected;
  final List<PlazaAuthorChoice> authors;
  final String title;
  final bool autoFocusSearch;

  @override
  State<_PlazaAuthorSheet> createState() => _PlazaAuthorSheetState();
}

class _PlazaAuthorSheetState extends State<_PlazaAuthorSheet> {
  final TextEditingController _searchController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final List<PlazaAuthorChoice> filtered = widget.authors
        .where((PlazaAuthorChoice choice) =>
            plazaAuthorMatchesQuery(choice, _query))
        .toList(growable: false);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: FractionallySizedBox(
        heightFactor: 0.82,
        child: Container(
          key: const ValueKey<String>('plaza-author-sheet'),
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
                          widget.title,
                          style: PlazaType.pageTitle(context).copyWith(
                            fontSize: 18,
                          ),
                        ),
                      ),
                      IconButton(
                        key: const ValueKey<String>('plaza-author-close'),
                        tooltip: '关闭画师选择',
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
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '同一位画师的片假名 / 罗马音 / 中文别名会归到一个画师实体；演示数据带示例别名。',
                      style: PlazaType.bodySmall(
                        context,
                        color: cs.onSurfaceVariant,
                      ).copyWith(fontSize: 12, height: 1.5),
                    ),
                  ),
                ),
                if (widget.selected != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        key: const ValueKey<String>('plaza-author-clear'),
                        onPressed: () => Navigator.of(context).pop(''),
                        style: TextButton.styleFrom(
                          minimumSize: const Size(48, 48),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        child: const Text('清除画师筛选'),
                      ),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                  child: TextField(
                    key: const ValueKey<String>('plaza-author-search'),
                    controller: _searchController,
                    autofocus: widget.autoFocusSearch,
                    onChanged: (String value) => setState(() => _query = value),
                    textInputAction: TextInputAction.search,
                    style: PlazaType.body(context).copyWith(fontSize: 14),
                    decoration: InputDecoration(
                      hintText: '搜画师名 / 片假名 / 罗马音',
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
                      suffixIcon: _query.isEmpty
                          ? null
                          : IconButton(
                              key: const ValueKey<String>(
                                'plaza-author-search-clear',
                              ),
                              tooltip: '清空搜索',
                              onPressed: () {
                                _searchController.clear();
                                setState(() => _query = '');
                              },
                              icon: Icon(
                                Icons.close_rounded,
                                size: 18,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                    ),
                  ),
                ),
                Expanded(
                  child: filtered.isEmpty
                      ? Center(
                          key: const ValueKey<String>('plaza-author-empty'),
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Text(
                              _query.trim().isEmpty
                                  ? '当前档位下还没有可选的画师。'
                                  : '没有找到匹配的画师。',
                              textAlign: TextAlign.center,
                              style: PlazaType.body(
                                context,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 20),
                          itemCount: filtered.length,
                          itemBuilder: (BuildContext context, int index) {
                            final PlazaAuthorChoice choice = filtered[index];
                            return _AuthorRow(
                              key: ValueKey<String>(
                                'plaza-author-option-${choice.name}',
                              ),
                              choice: choice,
                              selected: widget.selected == choice.name,
                              onTap: () =>
                                  Navigator.of(context).pop(choice.name),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AuthorRow extends StatelessWidget {
  const _AuthorRow({
    super.key,
    required this.choice,
    required this.selected,
    required this.onTap,
  });

  final PlazaAuthorChoice choice;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String aliases = choice.aliases.join(' · ');
    return Material(
      color: selected ? cs.primaryContainer : Colors.transparent,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
            child: Row(
              children: <Widget>[
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: selected
                        ? cs.primary.withValues(alpha: 0.16)
                        : cs.secondaryContainer,
                    shape: BoxShape.circle,
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    choice.name.isEmpty ? '?' : choice.name.substring(0, 1),
                    style: PlazaType.body(context).copyWith(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: selected
                          ? cs.onPrimaryContainer
                          : cs.onSecondaryContainer,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        choice.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: PlazaType.itemTitle(context).copyWith(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                          color:
                              selected ? cs.onPrimaryContainer : cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        aliases.isEmpty
                            ? '${choice.listCount} 份清单'
                            : '$aliases · ${choice.listCount} 份清单',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: PlazaType.meta(context).copyWith(fontSize: 11.5),
                      ),
                    ],
                  ),
                ),
                if (selected) ...<Widget>[
                  const SizedBox(width: 6),
                  Icon(
                    Icons.check_circle_rounded,
                    size: 20,
                    color: cs.onPrimaryContainer,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
