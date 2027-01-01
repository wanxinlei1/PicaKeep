/// 管理员给清单设置的「置顶 / 推荐」徽标（卡片、详情 Hero 共用）。
///
/// 两个 flag 都只由管理员在「整改清单」页调整；没有设置时返回空。
library;

import 'package:flutter/material.dart';

import '../moderation_store.dart';
import '../tokens.dart';

class ListAdminFlagBadges extends StatelessWidget {
  const ListAdminFlagBadges({super.key, required this.listId});

  final String listId;

  @override
  Widget build(BuildContext context) {
    final ModerationStore store = ModerationStore.instance;
    final bool pinned = store.isListPinned(listId);
    final bool recommended = store.isListRecommended(listId);
    if (!pinned && !recommended) return const SizedBox.shrink();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (pinned)
          _FlagBadge(
            key: ValueKey<String>('list-pinned-badge-$listId'),
            label: '置顶',
            icon: Icons.vertical_align_top_rounded,
          ),
        if (pinned && recommended) const SizedBox(width: 6),
        if (recommended)
          _FlagBadge(
            key: ValueKey<String>('list-recommended-badge-$listId'),
            label: '推荐',
            icon: Icons.star_rounded,
          ),
      ],
    );
  }
}

class _FlagBadge extends StatelessWidget {
  const _FlagBadge({
    super.key,
    required this.label,
    required this.icon,
  });

  final String label;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      height: 24,
      padding: const EdgeInsets.only(left: 7, right: 8),
      decoration: BoxDecoration(
        color: cs.tertiaryContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(icon, size: 12, color: cs.onTertiaryContainer),
          const SizedBox(width: 3),
          Text(
            label,
            maxLines: 1,
            style: PlazaType.badge(
              context,
              color: cs.onTertiaryContainer,
            ),
          ),
        ],
      ),
    );
  }
}
