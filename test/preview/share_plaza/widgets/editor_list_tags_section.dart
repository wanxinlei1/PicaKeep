/// 编辑器 · 「清单标签」固定词表区块。
///
/// 只展示已选标签与入口；点入口打开 [showPlazaListTagPickerSheet]，最多
/// [kPlazaListTagLimit] 个。清单标签参与广场的 Comiket / 作者 / 分类筛选，因此
/// 不允许自由输入；条目自己的「自定义标签」仍在该条目的展开卡片里单独编辑。
library;

import 'package:flutter/material.dart';

import '../plaza_discovery.dart';
import '../tokens.dart';

class EditorListTagsSection extends StatelessWidget {
  const EditorListTagsSection({
    super.key,
    required this.tags,
    required this.onPick,
  });

  final List<String> tags;
  final VoidCallback onPick;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final int themeCount = plazaThemeTagCount(tags);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              '清单标签',
              style: PlazaType.itemTitle(context).copyWith(
                fontSize: 14.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            const Spacer(),
            Text(
              '主题 $themeCount/$kPlazaThemeTagLimit · 共 ${tags.length}/$kPlazaListTagLimit',
              key: const ValueKey<String>('editor-list-tags-count'),
              maxLines: 1,
              style: PlazaType.meta(context).copyWith(fontSize: 11),
            ),
          ],
        ),
        const SizedBox(height: 8),
        const _ListTagsGuide(),
        if (tags.isNotEmpty) ...<Widget>[
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              for (final String tag in tags)
                Container(
                  key: ValueKey<String>('editor-list-tag-$tag'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: cs.primaryContainer,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: cs.primary.withValues(alpha: 0.22),
                    ),
                  ),
                  child: Text(
                    '#$tag',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: PlazaType.badge(
                      context,
                      color: cs.onPrimaryContainer,
                    ).copyWith(fontSize: 11.5),
                  ),
                ),
            ],
          ),
        ],
        const SizedBox(height: 8),
        OutlinedButton.icon(
          key: const ValueKey<String>('editor-list-tags-pick'),
          onPressed: onPick,
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 48),
            padding: const EdgeInsets.symmetric(horizontal: 14),
          ),
          icon: const Icon(Icons.sell_outlined, size: 16),
          label: Text(tags.isEmpty ? '从固定词表选标签' : '编辑清单标签'),
        ),
      ],
    );
  }
}

class _ListTagsGuide extends StatelessWidget {
  const _ListTagsGuide();

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey<String>('editor-list-tags-guide'),
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: cs.outlineVariant.withValues(alpha: 0.8),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '怎么选？照着这几个问题填',
            style: PlazaType.meta(
              context,
              fontWeight: FontWeight.w600,
            ).copyWith(fontSize: 11),
          ),
          const SizedBox(height: 6),
          const _GuideRow(
            key: ValueKey<String>('editor-list-tags-guide-xp'),
            label: 'XP 方向',
            hint: '戳中哪种偏好？ 如 纯爱 / 后宫 / 年上',
          ),
          const _GuideRow(
            key: ValueKey<String>('editor-list-tags-guide-theme'),
            label: '主题是什么',
            hint: '主要写什么？ 如 悬疑 / 奇幻 / 职场',
          ),
          const _GuideRow(
            key: ValueKey<String>('editor-list-tags-guide-mood'),
            label: '特点 / 气质',
            hint: '读起来什么感觉？ 如 深夜 / 治愈 / 慢阅读',
          ),
          const _GuideRow(
            key: ValueKey<String>('editor-list-tags-guide-format'),
            label: '形式 / 场次',
            hint: '短篇集 / 画集 / 同人？含 Comiket 本选 C110 / C109 / C108',
          ),
          const SizedBox(height: 5),
          Text(
            '前两行 + 形式/Comiket 场次 = 主题标签（≤5，参与筛选）；特点/气质 = 描述标签（只展示）。总上限 12，描述可补足。',
            style: PlazaType.meta(context).copyWith(
              fontSize: 10.5,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }
}

class _GuideRow extends StatelessWidget {
  const _GuideRow({
    super.key,
    required this.label,
    required this.hint,
  });

  final String label;
  final String hint;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 62,
            child: Text(
              label,
              style: PlazaType.meta(
                context,
                color: cs.onSurface,
                fontWeight: FontWeight.w600,
              ).copyWith(fontSize: 10.5, height: 1.4),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              hint,
              style: PlazaType.meta(context).copyWith(
                fontSize: 10.5,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
