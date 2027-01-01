/// 档位徽标与自定义标签胶囊（卡片 / 详情共用）。
///
/// 档位只通过徽标、锁图标和文案表达：全年龄 / 已筛选 / 含 R18 条目 / R18。
/// 不出现任何工程编号，也不显示被隐藏条目的数量。
library;

import 'package:flutter/material.dart';

import '../models.dart';
import '../tokens.dart';

/// 档位徽标。颜色全部来自 [ColorScheme] 的容器色 + 对应 on 色。
class ShelfBadge extends StatelessWidget {
  const ShelfBadge({super.key, required this.list, required this.shelf});

  final ShareList list;
  final ShareShelf shelf;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String label = list.badgeLabel(shelf);

    final (Color background, Color foreground, IconData icon, String tip) =
        switch ((shelf, list.type)) {
      (ShareShelf.r18, ShareListType.matureOnly) => (
          cs.errorContainer,
          cs.onErrorContainer,
          Icons.lock_outline_rounded,
          '仅限成年人阅读的清单',
        ),
      (ShareShelf.r18, ShareListType.mixed) => (
          cs.tertiaryContainer,
          cs.onTertiaryContainer,
          Icons.lock_open_outlined,
          '这份清单包含 R18 条目，R18 档可查看全部',
        ),
      (ShareShelf.allAges, ShareListType.mixed) => (
          cs.secondaryContainer,
          cs.onSecondaryContainer,
          Icons.filter_alt_outlined,
          '本档仅展示全年龄条目',
        ),
      (_, ShareListType.hidden) => (
          cs.errorContainer,
          cs.onErrorContainer,
          Icons.visibility_off_outlined,
          '这份清单已设为不显示',
        ),
      _ => (
          cs.secondaryContainer,
          cs.onSecondaryContainer,
          Icons.shield_outlined,
          '所有访客都可以阅读',
        ),
    };

    Widget badge = Container(
      height: 24,
      padding: const EdgeInsets.only(left: 7, right: 8),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(PlazaRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(icon, size: 12, color: foreground),
          const SizedBox(width: 4),
          Text(
            label,
            maxLines: 1,
            style: PlazaType.badge(context, color: foreground),
          ),
        ],
      ),
    );
    badge = Tooltip(message: tip, child: badge);
    return Semantics(
      label: '档位：$label',
      child: ExcludeSemantics(child: badge),
    );
  }
}

/// 自定义标签胶囊。传入的 [label] 已含 `#`（例如 `#慢阅读`）。
class TagPill extends StatelessWidget {
  const TagPill({super.key, required this.label, this.dense = false});

  final String label;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: dense ? 6 : 7,
        vertical: dense ? 2 : 3,
      ),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(PlazaRadius.pill),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: PlazaType.tag(
          context,
          color: cs.onSurfaceVariant,
        ).copyWith(fontSize: dense ? 11 : 11.5),
      ),
    );
  }
}
