/// 广场「分类」分区的选择底部 sheet。
///
/// 分类来自固定词表（[PlazaTagGroup.inCategorySheet]），按 XP 向 / 题材 /
/// 氛围与节奏 / 形式 / 场景分组；只展示当前档位与来源下至少命中一份清单的
/// 标签及命中数，避免点到必然为空的分类。选中一个标签后返回它；取消返回 null。
library;

import 'package:flutter/material.dart';

import '../plaza_discovery.dart';
import '../tokens.dart';

Future<String?> showPlazaCategorySheet(
  BuildContext context, {
  required String? selected,
  required Map<String, int> counts,
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (BuildContext sheetContext) =>
        _PlazaCategorySheet(selected: selected, counts: counts),
  );
}

class _PlazaCategorySheet extends StatelessWidget {
  const _PlazaCategorySheet({required this.selected, required this.counts});

  final String? selected;
  final Map<String, int> counts;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final List<Widget> groups = <Widget>[];
    for (final PlazaTagGroup group in PlazaTagGroup.values) {
      if (!group.inCategorySheet) continue;
      final List<String> tags = <String>[
        for (final String tag in plazaTagNamesInGroup(group))
          if ((counts[tag] ?? 0) > 0) tag,
      ];
      if (tags.isEmpty) continue;
      groups.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(left: 2, bottom: 8),
                child: Text(
                  group.label,
                  style: PlazaType.sectionTitle(
                    context,
                  ).copyWith(fontSize: 14.5),
                ),
              ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  for (final String tag in tags)
                    FilterChip(
                      key: ValueKey<String>('plaza-category-tag-$tag'),
                      label: Text('$tag · ${counts[tag]}'),
                      selected: selected == tag,
                      showCheckmark: false,
                      onSelected: (_) => Navigator.of(context).pop(tag),
                      labelStyle: PlazaType.body(context).copyWith(
                        fontSize: 13,
                        fontWeight:
                            selected == tag ? FontWeight.w700 : FontWeight.w500,
                        color: selected == tag
                            ? cs.onPrimaryContainer
                            : cs.onSurface,
                      ),
                      selectedColor: cs.primaryContainer,
                      backgroundColor: cs.surfaceContainerLow,
                      side: BorderSide(
                        color: selected == tag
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
        ),
      );
    }

    return FractionallySizedBox(
      heightFactor: 0.82,
      child: Container(
        key: const ValueKey<String>('plaza-category-sheet'),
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
                        '选择分类',
                        style: PlazaType.pageTitle(context).copyWith(
                          fontSize: 18,
                        ),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey<String>(
                        'plaza-category-close',
                      ),
                      tooltip: '关闭分类选择',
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
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '分类只筛主题标签（XP 向 / 题材 / 形式）；描述标签只作展示。仅列出当前档位和来源下有清单的标签。',
                    style: PlazaType.bodySmall(
                      context,
                      color: cs.onSurfaceVariant,
                    ).copyWith(fontSize: 12.5, height: 1.55),
                  ),
                ),
              ),
              if (selected != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(
                      key: const ValueKey<String>('plaza-category-clear'),
                      onPressed: () => Navigator.of(context).pop(''),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      child: const Text('清除分类'),
                    ),
                  ),
                ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 2, 16, 20),
                  children: groups.isEmpty
                      ? <Widget>[
                          Padding(
                            padding: const EdgeInsets.only(top: 28),
                            child: Text(
                              '当前档位和来源下还没有可用的分类。',
                              textAlign: TextAlign.center,
                              style: PlazaType.body(
                                context,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ]
                      : groups,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
