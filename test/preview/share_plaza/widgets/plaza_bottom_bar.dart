/// 预览底栏：复刻项目 `NaviPane`（`lib/components/navigation_bar.dart`）的
/// 移动端常态。
///
/// * 高 58 + 底部安全区；顶部 0.6px `outlineVariant` 细线；
/// * 纯图标 tab（我 / AI / 收藏 / 探索 / 广场），不显示文字标签；
/// * 选中图标落在 64×28、半径 32 的 `secondaryContainer` 胶囊里；
/// * 图标按钮同时带 `Tooltip` 与 `Semantics`（button + selected + label），
///   点击区为每个 tab 整格（≥58 高）。
///
/// 这里不 import 项目 NaviPane：它挂在 `components.dart` 上，依赖全局 App /
/// 状态控制器 / 动效桥，不能在独立预览里安全使用；所以按几何与配色参数复刻。
library;

import 'package:flutter/material.dart';

import '../tokens.dart';

/// 底部五个 tab 的显示数据（纯图标；label 只用于 Tooltip / 读屏 / 占位提示）。
class PlazaBottomTab {
  const PlazaBottomTab({
    required this.label,
    required this.icon,
    required this.activeIcon,
  });

  final String label;
  final IconData icon;
  final IconData activeIcon;
}

const List<PlazaBottomTab> plazaBottomTabs = <PlazaBottomTab>[
  PlazaBottomTab(
    label: '我',
    icon: Icons.person_outline,
    activeIcon: Icons.person,
  ),
  PlazaBottomTab(
    label: 'AI',
    icon: Icons.smart_toy_outlined,
    activeIcon: Icons.smart_toy,
  ),
  PlazaBottomTab(
    label: '收藏',
    icon: Icons.local_activity_outlined,
    activeIcon: Icons.local_activity,
  ),
  PlazaBottomTab(
    label: '探索',
    icon: Icons.explore_outlined,
    activeIcon: Icons.explore,
  ),
  PlazaBottomTab(
    label: '广场',
    icon: Icons.public_outlined,
    activeIcon: Icons.public,
  ),
];

class PlazaBottomBar extends StatelessWidget {
  const PlazaBottomBar({
    super.key,
    required this.selectedIndex,
    required this.onSelected,
  });

  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surface,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: cs.outlineVariant, width: 0.6),
          ),
        ),
        child: SafeArea(
          top: false,
          // heightFactor: 1 —— bottomNavigationBar 收到的是松约束，Center 若按
          // 最大高度撑开会独占整屏、把页面 body 挤成 0 高。这里只包住 58 高的栏。
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
              child: SizedBox(
                height: 58,
                child: Semantics(
                  container: true,
                  explicitChildNodes: true,
                  label: '底部导航',
                  child: Row(
                    children: <Widget>[
                      for (int index = 0; index < plazaBottomTabs.length; index++)
                        Expanded(
                          child: _PlazaNavTab(
                            tab: plazaBottomTabs[index],
                            selected: selectedIndex == index,
                            onTap: () => onSelected(index),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PlazaNavTab extends StatelessWidget {
  const _PlazaNavTab({
    required this.tab,
    required this.selected,
    required this.onTap,
  });

  final PlazaBottomTab tab;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Color iconColor = selected ? cs.onSecondaryContainer : cs.onSurfaceVariant;
    return Tooltip(
      message: tab.label,
      excludeFromSemantics: true,
      waitDuration: const Duration(milliseconds: 500),
      child: Semantics(
        button: true,
        selected: selected,
        label: tab.label,
        onTap: onTap,
        excludeSemantics: true,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(14),
          child: SizedBox.expand(
            child: Center(
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOutCubic,
                width: selected ? 64 : 32,
                height: 28,
                decoration: BoxDecoration(
                  color: selected
                      ? cs.secondaryContainer
                      : cs.secondaryContainer.withValues(alpha: 0),
                  borderRadius: BorderRadius.circular(32),
                ),
                child: Center(
                  child: Icon(
                    selected ? tab.activeIcon : tab.icon,
                    size: 24,
                    color: iconColor,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
