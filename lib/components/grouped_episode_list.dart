import 'package:flutter/material.dart';

/// 按「组」展示的章节列表（通用组件，不依赖任何具体源或数据模型）。
///
/// ## 为什么需要它
///
/// 有些源的章节在数据里本来就是**分组的**（单话 / 单行本 / 番外篇），但阅读器
/// 用的是 `chapters` 的**平铺顺序**按 1-based 序号取章节
/// （`loadEpNetwork(ep)` → `keys.elementAt(ep - 1)`）。于是展示层有两条互斥的路：
///
/// 1. **按分组重排出 `episodes` 列表** —— 阅读器会按错序号取章节，**禁止**；
/// 2. **保持平铺列表不变，只改变展示分组** —— 本组件走这条：
///    调用方把每章的「全局 1-based 序号」交给本组件，点击/长按原样回调这些序号。
///
/// 因此本组件**不做任何序号映射**：`groups` 里给的就是最终要回传给阅读器的序号。
/// 这个约束写进 [EpisodeGroup.episodes] 的注释，调用方算错就是调用方的问题，
/// 组件不替它「猜」。
///
/// ## 交互口径（与平铺网格 `OnlineComicEpisodesList` 对齐）
///
/// - 每章一个可点格子，回调参数是 1-based 全局序号；
/// - 每组默认折叠到 [defaultCollapseCount] 条，点「显示全部」展开；
/// - 组头显示组名与该组章节数（**该组**条数，不是全书条数——分组视图里
///   这个数字和「章节 (N)」不是一回事）；
/// - 章节名里的隐藏链接（venera 的 `onClick` 标记）由调用方在传入前剥离，
///   本组件不认识这类语法。
class GroupedEpisodeList extends StatefulWidget {
  const GroupedEpisodeList({
    super.key,
    required this.groups,
    required this.labelOf,
    required this.onEpisodeTap,
    this.onEpisodeLongPress,
    this.subtitle,
    this.collapsible = true,
    this.defaultCollapseCount = 20,
  });

  /// 分组列表；**顺序即展示顺序**（通常是源数据里的组顺序）。
  ///
  /// 空列表等价于「没有章节」，调用方应自行判断是否整块不渲染；只有一组时
  /// 仍按组渲染（带组名标题），是否退化成平铺由调用方决定——本组件不替它
  /// 做「值不值得分组」的价值判断。
  final List<EpisodeGroup> groups;

  /// 全局 1-based 序号 → 章节显示名。
  ///
  /// 显示名由调用方提供而不是在 [EpisodeGroup] 里成对存「序号 + 名字」：同一个
  /// 全局序号在数据里的名字只有一份，两处各存会让「同一章两个名字」成为可能。
  final String Function(int ep) labelOf;

  /// 章节点击：参数是**全局** 1-based 章节序号。
  final void Function(int ep) onEpisodeTap;

  /// 章节长按（可选）：同样是全局 1-based 序号。
  final void Function(int ep)? onEpisodeLongPress;

  /// 章节区标题下方的固定说明（可选）。
  final String? subtitle;

  final bool collapsible;
  final int defaultCollapseCount;

  @override
  State<GroupedEpisodeList> createState() => _GroupedEpisodeListState();
}

/// 一个章节组。
class EpisodeGroup {
  const EpisodeGroup({required this.name, required this.episodes});

  /// 组名（源给出的原文，不翻译：它是数据，不是界面文案）。
  final String name;

  /// 组内章节的**全局 1-based 序号**，顺序即组内展示顺序。
  ///
  /// ⚠️ 必须是全局序号，不是组内偏移。用组内偏移会让阅读器打开错的章节
  /// （详见 [GroupedEpisodeList] 的类注释）。
  final List<int> episodes;

  /// 组名是否可直接当标题用：空组名折成默认文案，避免空标题把内容顶下去。
  String get displayName => name.trim().isEmpty ? '未命名分组' : name.trim();
}

class _GroupedEpisodeListState extends State<GroupedEpisodeList> {
  /// 每个组独立的展开状态。
  ///
  /// key 用「组下标」而不是组名：源里出现两个同名组（如两个「番外篇」）时，
  /// 按名字记录会让展开一个、另一个也跟着展开。下标在同一份数据内稳定。
  final Set<int> _expandedGroups = <int>{};
  bool _reversed = false;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;

    final groups = widget.groups
        .where((g) => g.episodes.isNotEmpty)
        .toList(growable: false);
    final total = groups.fold<int>(0, (sum, g) => sum + g.episodes.length);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text('章节 ($total)', style: textTheme.titleSmall),
            ),
            if (total > 1)
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: _reversed ? '正序' : '倒序',
                icon: Icon(
                  _reversed ? Icons.arrow_downward : Icons.arrow_upward,
                  size: 20,
                ),
                onPressed: () => setState(() => _reversed = !_reversed),
              ),
          ],
        ),
        if (widget.subtitle != null)
          Text(
            widget.subtitle!,
            style: textTheme.bodySmall
                ?.copyWith(color: colorScheme.onSurfaceVariant),
          ),
        const SizedBox(height: 4),
        for (var i = 0; i < groups.length; i++)
          _buildGroup(context, i, groups[i], textTheme, colorScheme),
      ],
    );
  }

  Widget _buildGroup(
    BuildContext context,
    int index,
    EpisodeGroup group,
    TextTheme textTheme,
    ColorScheme colorScheme,
  ) {
    final count = group.episodes.length;
    // 折叠按「这一组」判断：单行本 113 章要收起，番外篇 20 章不必收。
    final canCollapse =
        widget.collapsible && count > widget.defaultCollapseCount;
    final expanded = _expandedGroups.contains(index);
    final shown = canCollapse && !expanded ? widget.defaultCollapseCount : count;
    // 倒序只在组内翻转，不改变组与组之间的先后：组的先后通常表达
    // 「主体 → 衍生」这类源方语义，整体翻转会把「番外篇」翻到「单话」前面。
    final episodes =
        _reversed ? group.episodes.reversed.toList() : group.episodes;
    final visible = episodes.take(shown).toList(growable: false);

    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.folder_outlined,
                  size: 16, color: colorScheme.onSurfaceVariant),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  group.displayName,
                  style: textTheme.titleSmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text(
                '$count',
                style: textTheme.bodySmall
                    ?.copyWith(color: colorScheme.onSurfaceVariant),
              ),
            ],
          ),
          const SizedBox(height: 8),
          GridView.builder(
            // 嵌套在详情页的滚动视图里：必须关掉自身滚动并给出固有高度
            // （shrinkWrap），否则会在无界高度约束下抛错。
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            padding: EdgeInsets.zero,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              crossAxisSpacing: 8,
              mainAxisSpacing: 8,
              childAspectRatio: 3.2,
            ),
            itemCount: visible.length,
            itemBuilder: (context, i) {
              final ep = visible[i];
              return _EpisodeCell(
                // 全局序号做 key：展开/收起与倒序切换时格子身份稳定，
                // 不会因为列表重排把「刚点过的格子」重建掉。
                key: ValueKey<int>(ep),
                label: widget.labelOf(ep),
                onTap: () => widget.onEpisodeTap(ep),
                onLongPress: widget.onEpisodeLongPress == null
                    ? null
                    : () => widget.onEpisodeLongPress!(ep),
              );
            },
          ),
          if (canCollapse)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () => setState(() {
                  if (!_expandedGroups.remove(index)) {
                    _expandedGroups.add(index);
                  }
                }),
                child: Text(expanded ? '收起' : '显示全部 ($count)'),
              ),
            ),
        ],
      ),
    );
  }
}

/// 单章格子：与 `OnlineComicEpisodesList` 的平铺格子同一视觉规格。
///
/// 单独抽出来是因为它在新版 Flutter 里可以用 `InkWell` 自带的 `onLongPress`，
/// 不需要在外层再套手势识别器；两处如果各写一份，圆角/内边距迟早会不一致。
class _EpisodeCell extends StatelessWidget {
  const _EpisodeCell({
    super.key,
    required this.label,
    required this.onTap,
    this.onLongPress,
  });

  final String label;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      onLongPress: onLongPress,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        alignment: Alignment.centerLeft,
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: textTheme.bodyMedium,
        ),
      ),
    );
  }
}