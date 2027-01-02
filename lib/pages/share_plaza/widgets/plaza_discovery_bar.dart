/// 广场单行发现栏：左侧文本下划线分区 Tab，右侧同行排序/筛选入口。
library;

import 'package:flutter/material.dart';

import '../tokens.dart';

const List<({String id, String label})> kPlazaDiscoverySections = [
  (id: 'hot', label: '热门'),
  (id: 'comiket', label: 'Comiket'),
  (id: 'artist', label: '画师'),
  (id: 'category', label: '分类'),
  (id: 'public', label: '公共'),
];

const List<({String id, String label})> kPlazaHotSorts = [
  (id: 'latest', label: '最新'),
  (id: 'month', label: '月'),
  (id: 'random', label: '随机推荐'),
  (id: 'hot', label: '热门'),
];

const List<({String id, String label})> kPlazaArtistSorts = [
  (id: 'latest', label: '最新'),
  (id: 'hot', label: '热门'),
  (id: 'random', label: '随机推荐'),
];

const List<String> kPlazaComiketPresets = ['110', '109', '108'];

class PlazaDiscoveryBar extends StatelessWidget {
  const PlazaDiscoveryBar({
    super.key,
    required this.section,
    required this.sort,
    required this.onSectionSelected,
    required this.onSortSelected,
    this.event,
    this.artist,
    this.tag,
    required this.onComiketSelected,
    required this.onRequestComiketInput,
    required this.onRequestArtistInput,
    required this.onClearArtist,
    required this.onOpenCategorySheet,
  });

  final String section;
  final String sort;
  final ValueChanged<String> onSectionSelected;
  final ValueChanged<String> onSortSelected;

  /// 仅数字字符串（例如 `'110'`），为空代表全部场次。
  final String? event;
  final String? artist;
  final String? tag;

  /// 传 null 代表全部场次；传数字字符串代表特定场次。
  final ValueChanged<String?> onComiketSelected;
  final VoidCallback onRequestComiketInput;
  final VoidCallback onRequestArtistInput;
  final VoidCallback onClearArtist;
  final VoidCallback onOpenCategorySheet;

  String _sortLabel(List<({String id, String label})> options) {
    for (final item in options) {
      if (item.id == sort) return item.label;
    }
    return options.first.label;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final reduced = MediaQuery.maybeDisableAnimationsOf(context) == true;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        border: Border(
          bottom: BorderSide(
            color: cs.outlineVariant.withValues(alpha: 0.75),
            width: 0.7,
          ),
        ),
      ),
      child: SizedBox(
        height: 48,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 10, 0),
          child: Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final item in kPlazaDiscoverySections) ...[
                        _DiscoveryTextTab(
                          key: ValueKey('plaza-section-${item.id}'),
                          label: item.label,
                          selected: section == item.id,
                          reducedMotion: reduced,
                          onTap: () => onSectionSelected(item.id),
                        ),
                        const SizedBox(width: 2),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 4),
              _buildTrailingSelector(context, cs),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTrailingSelector(BuildContext context, ColorScheme cs) {
    switch (section) {
      case 'hot':
        return PopupMenuButton<String>(
          key: const ValueKey('plaza-sort-menu'),
          tooltip: '排序方式',
          position: PopupMenuPosition.under,
          color: cs.surfaceContainerHigh,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          constraints: const BoxConstraints(minWidth: 156),
          onSelected: onSortSelected,
          itemBuilder: (_) => [
            for (final item in kPlazaHotSorts)
              PopupMenuItem<String>(
                value: item.id,
                height: 48,
                child: _MenuRow(label: item.label, selected: sort == item.id),
              ),
          ],
          child: _SelectorLabel(label: _sortLabel(kPlazaHotSorts)),
        );
      case 'comiket':
        return PopupMenuButton<String>(
          key: const ValueKey('plaza-comiket-menu'),
          tooltip: '选择场次',
          position: PopupMenuPosition.under,
          color: cs.surfaceContainerHigh,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          constraints: const BoxConstraints(minWidth: 156),
          onSelected: (value) {
            if (value == '__custom__') {
              onRequestComiketInput();
            } else if (value == '__all__') {
              onComiketSelected(null);
            } else {
              onComiketSelected(value);
            }
          },
          itemBuilder: (_) => [
            PopupMenuItem<String>(
              value: '__all__',
              height: 48,
              child: _MenuRow(label: '全部场次', selected: event == null),
            ),
            for (final preset in kPlazaComiketPresets)
              PopupMenuItem<String>(
                value: preset,
                height: 48,
                child: _MenuRow(label: 'C$preset', selected: event == preset),
              ),
            const PopupMenuDivider(),
            const PopupMenuItem<String>(
              value: '__custom__',
              height: 48,
              child: _MenuRow(label: '输入场次…', selected: false),
            ),
          ],
          child: _SelectorLabel(label: event == null ? '全部场次' : 'C$event'),
        );
      case 'artist':
        return PopupMenuButton<String>(
          key: const ValueKey('plaza-artist-menu'),
          tooltip: '画师筛选与排序',
          position: PopupMenuPosition.under,
          color: cs.surfaceContainerHigh,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          constraints: const BoxConstraints(minWidth: 168),
          onSelected: (value) {
            if (value == '__custom__') {
              onRequestArtistInput();
            } else {
              if (artist != null) onClearArtist();
              onSortSelected(value);
            }
          },
          itemBuilder: (_) => [
            for (final item in kPlazaArtistSorts)
              PopupMenuItem<String>(
                value: item.id,
                height: 48,
                child: _MenuRow(
                  label: item.label,
                  selected: artist == null && sort == item.id,
                ),
              ),
            const PopupMenuDivider(),
            PopupMenuItem<String>(
              value: '__custom__',
              height: 48,
              child: _MenuRow(
                label: artist == null ? '输入画师…' : '修改画师（$artist）',
                selected: artist != null,
              ),
            ),
          ],
          child: _SelectorLabel(
            label: artist != null && artist!.isNotEmpty
                ? '画师 · $artist'
                : _sortLabel(kPlazaArtistSorts),
          ),
        );
      case 'category':
        return InkWell(
          key: const ValueKey('plaza-category-trigger'),
          borderRadius: BorderRadius.circular(8),
          onTap: onOpenCategorySheet,
          child: _SelectorLabel(
            label: tag == null || tag!.isEmpty ? '选择分类' : '分类 · $tag',
          ),
        );
      case 'public':
        return Padding(
          padding: const EdgeInsets.only(right: 4),
          child: Text(
            '公共 + 半公共',
            maxLines: 1,
            style: PlazaType.body(context).copyWith(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: cs.primary,
            ),
          ),
        );
      default:
        return const SizedBox.shrink();
    }
  }
}

class _DiscoveryTextTab extends StatelessWidget {
  const _DiscoveryTextTab({
    super.key,
    required this.label,
    required this.selected,
    required this.reducedMotion,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final bool reducedMotion;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: SizedBox(
          height: 48,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  style: PlazaType.body(context).copyWith(
                    fontSize: 14,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected ? cs.primary : cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 5),
                AnimatedContainer(
                  duration: reducedMotion
                      ? Duration.zero
                      : const Duration(milliseconds: 160),
                  curve: Curves.easeOut,
                  width: selected ? 18 : 0,
                  height: 2.5,
                  decoration: BoxDecoration(
                    color: cs.primary,
                    borderRadius: BorderRadius.circular(2),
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

class _SelectorLabel extends StatelessWidget {
  const _SelectorLabel({required this.label});
  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 48, maxWidth: 140),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PlazaType.body(context).copyWith(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: cs.primary,
                ),
              ),
            ),
            const SizedBox(width: 2),
            Icon(Icons.expand_more_rounded, size: 18, color: cs.primary),
          ],
        ),
      ),
    );
  }
}

class _MenuRow extends StatelessWidget {
  const _MenuRow({required this.label, required this.selected});
  final String label;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      children: [
        Expanded(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: PlazaType.body(context).copyWith(
              fontSize: 14,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              color: selected ? cs.primary : cs.onSurface,
            ),
          ),
        ),
        if (selected) ...[
          const SizedBox(width: 8),
          Icon(Icons.check_rounded, size: 18, color: cs.primary),
        ],
      ],
    );
  }
}
