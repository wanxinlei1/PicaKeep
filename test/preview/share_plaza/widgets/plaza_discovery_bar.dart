/// 广场发现筛选栏：热门 / Comiket / 画师 / 分类 / 公共分区（文字 + 选中下划线）。
///
/// 整条栏由 PlazaPage 放在顶栏与 feed 之间，向下滚时收起、向上滚或回顶时回来。
/// 每个分区右侧都有各自不同的下拉（热门：最新/月/随机推荐；Comiket：C108/C109/
/// C[输入]；画师：热门/随机推荐/最新/输入；分类：分类选择面板；公共：只读说明
/// 「公共 + 半公共」），互相独立保留。
library;

import 'package:flutter/material.dart';

import '../plaza_discovery.dart';
import '../tokens.dart';

class PlazaDiscoveryBar extends StatelessWidget {
  const PlazaDiscoveryBar({
    super.key,
    required this.filter,
    required this.onSectionChanged,
    required this.onHotRangeChanged,
    required this.onEventChanged,
    required this.onPickCustomEvent,
    required this.onAuthorAction,
    required this.onPickCategory,
  });

  final PlazaDiscoveryFilter filter;
  final ValueChanged<PlazaSection> onSectionChanged;
  final ValueChanged<PlazaHotRange> onHotRangeChanged;
  final ValueChanged<String> onEventChanged;
  final VoidCallback onPickCustomEvent;
  final ValueChanged<PlazaAuthorAction> onAuthorAction;
  final VoidCallback onPickCategory;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey<String>('plaza-discovery-bar'),
      color: cs.surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // ── 分区 tabs（同款文字下划线）+ 右侧分区专属下拉 ────────────
          SizedBox(
            height: 48,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 12, 0),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: SingleChildScrollView(
                      key: const ValueKey<String>('plaza-section-tabs'),
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: <Widget>[
                          for (final PlazaSection section
                              in PlazaSection.values) ...<Widget>[
                            _DiscoveryTextTab(
                              key: ValueKey<String>(
                                'plaza-section-${section.name}',
                              ),
                              label: section.label,
                              semanticPrefix: '分区',
                              selected: filter.section == section,
                              onTap: () => onSectionChanged(section),
                              horizontalPadding: 8,
                            ),
                            if (section != PlazaSection.values.last)
                              const SizedBox(width: 2),
                          ],
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  _buildSelector(context),
                ],
              ),
            ),
          ),
          Divider(
            height: 1,
            thickness: 0.7,
            color: cs.outlineVariant.withValues(alpha: 0.75),
          ),
        ],
      ),
    );
  }

  /// 每个分区一个不同的右侧下拉；切换分区后各自的选中值仍保存在 filter 里。
  Widget _buildSelector(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    // 菜单按用户指定顺序：C108、C109、C110，最后是「输入场次…」。
    final List<String> events =
        plazaTagNamesInGroup(PlazaTagGroup.event).reversed.toList();
    switch (filter.section) {
      case PlazaSection.hot:
        return PopupMenuButton<PlazaHotRange>(
          key: const ValueKey<String>('plaza-section-selector'),
          tooltip: '切换热门范围',
          position: PopupMenuPosition.under,
          color: cs.surfaceContainerHigh,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          constraints: const BoxConstraints(minWidth: 168),
          onSelected: onHotRangeChanged,
          itemBuilder: (BuildContext context) =>
              <PopupMenuEntry<PlazaHotRange>>[
            for (final PlazaHotRange range in PlazaHotRange.values)
              PopupMenuItem<PlazaHotRange>(
                key: ValueKey<String>('plaza-hot-${range.name}'),
                value: range,
                height: 48,
                child: _MenuRow(
                  label: range.label,
                  selected: filter.hotRange == range,
                ),
              ),
          ],
          child: _SelectorLabel(
            label: filter.hotRange.label,
            semanticsLabel: '热门范围 ${filter.hotRange.label}',
          ),
        );
      case PlazaSection.cxx:
        return PopupMenuButton<String>(
          key: const ValueKey<String>('plaza-section-selector'),
          tooltip: '选择 Comiket 场次',
          position: PopupMenuPosition.under,
          color: cs.surfaceContainerHigh,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          constraints: const BoxConstraints(minWidth: 168),
          onSelected: (String value) {
            if (value == _cxxInputValue) {
              onPickCustomEvent();
            } else {
              onEventChanged(value);
            }
          },
          itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
            for (final String event in events)
              PopupMenuItem<String>(
                key: ValueKey<String>('plaza-cxx-$event'),
                value: event,
                height: 48,
                child: _MenuRow(
                  label: event,
                  selected: filter.eventTag == event,
                ),
              ),
            const PopupMenuItem<String>(
              key: ValueKey<String>('plaza-cxx-input'),
              value: _cxxInputValue,
              height: 48,
              child: Text('输入场次…'),
            ),
          ],
          child: _SelectorLabel(
            label: filter.eventTag ?? '选择场次',
            semanticsLabel: 'Comiket 场次 ${filter.eventTag ?? '未选择'}',
          ),
        );
      case PlazaSection.author:
        final String authorLabel = switch (filter.authorAction) {
          PlazaAuthorAction.hot => '热门',
          PlazaAuthorAction.random => '随机推荐',
          PlazaAuthorAction.latest => '最新',
          PlazaAuthorAction.input =>
            filter.authorName == null ? '选择画师' : '画师 · ${filter.authorName}',
        };
        return PopupMenuButton<PlazaAuthorAction>(
          key: const ValueKey<String>('plaza-author-picker'),
          tooltip: '画师推荐方式',
          position: PopupMenuPosition.under,
          color: cs.surfaceContainerHigh,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          constraints: const BoxConstraints(minWidth: 168),
          onSelected: onAuthorAction,
          itemBuilder: (BuildContext context) =>
              <PopupMenuEntry<PlazaAuthorAction>>[
            for (final PlazaAuthorAction action in PlazaAuthorAction.values)
              PopupMenuItem<PlazaAuthorAction>(
                key: ValueKey<String>('plaza-author-${action.name}'),
                value: action,
                height: 48,
                child: _MenuRow(
                  label: action.label,
                  selected: filter.authorAction == action,
                ),
              ),
          ],
          child: _SelectorLabel(
            label: authorLabel,
            semanticsLabel: filter.authorAction == PlazaAuthorAction.input &&
                    filter.authorName != null
                ? '已选画师 ${filter.authorName}，点按切换画师方式'
                : '画师方式 $authorLabel',
          ),
        );
      case PlazaSection.category:
        return _SheetSelector(
          key: const ValueKey<String>('plaza-category-picker'),
          label: filter.categoryTag == null
              ? '选择分类'
              : '分类 · ${filter.categoryTag}',
          semanticsLabel: filter.categoryTag == null
              ? '选择分类'
              : '已选分类 ${filter.categoryTag}，点按更换',
          onTap: onPickCategory,
        );
      case PlazaSection.public:
        return Padding(
          padding: const EdgeInsets.only(right: 4),
          child: Text(
            '公共 + 半公共',
            key: const ValueKey<String>('plaza-public-scope'),
            style: PlazaType.meta(context).copyWith(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: cs.primary,
            ),
          ),
        );
    }
  }
}

const String _cxxInputValue = '__input_cxx__';

/// 来源 tabs 与分区 tabs 共用的同款组件：文字 + 选中项下划线。
class _DiscoveryTextTab extends StatelessWidget {
  const _DiscoveryTextTab({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    required this.semanticPrefix,
    this.horizontalPadding = 10,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final String semanticPrefix;
  final double horizontalPadding;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      label: '$semanticPrefix $label',
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: SizedBox(
          height: 48,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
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
                  duration: const Duration(milliseconds: 160),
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

/// 右侧分区专属下拉的触发外观：主色文字 + 向下箭头（类似探索页「主页推荐 ⌄」）。
class _SelectorLabel extends StatelessWidget {
  const _SelectorLabel({required this.label, required this.semanticsLabel});

  final String label;
  final String semanticsLabel;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: semanticsLabel,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48, maxWidth: 140),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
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
              Icon(
                Icons.expand_more_rounded,
                size: 18,
                color: cs.primary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SheetSelector extends StatelessWidget {
  const _SheetSelector({
    super.key,
    required this.label,
    required this.semanticsLabel,
    required this.onTap,
  });

  final String label;
  final String semanticsLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: _SelectorLabel(label: label, semanticsLabel: semanticsLabel),
    );
  }
}

class _MenuRow extends StatelessWidget {
  const _MenuRow({required this.label, required this.selected});

  final String label;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Row(
      children: <Widget>[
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
        if (selected) Icon(Icons.check_rounded, size: 18, color: cs.primary),
      ],
    );
  }
}
