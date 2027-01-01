/// 隐藏的「预览控制」底部面板：只有长按广场标题「广场」才会打开。
///
/// 产品界面里没有任何常驻调试按钮；面板里的选项只改 [PreviewController]：
/// 页面状态（有内容 / 加载中 / 空 / 离线缓存 / 错误）、R18 开关、当前档位、
/// 主题浅/深、重置演示数据。切换实时生效，点「完成」/下滑关闭。
library;

import 'package:flutter/material.dart';

import '../models.dart';
import '../preview_controller.dart';
import '../tokens.dart';
import 'plaza_segmented_tabs.dart';

/// 弹出预览控制面板。调用方必须位于 [PreviewScope] 之下（广场页顶栏）。
Future<void> showPreviewControlsSheet(BuildContext context) {
  final PreviewController controller = PreviewScope.of(context);
  final ColorScheme cs = Theme.of(context).colorScheme;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: cs.surfaceContainerLow,
    barrierColor: cs.scrim.withValues(alpha: 0.40),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(PlazaRadius.sheet),
      ),
    ),
    clipBehavior: Clip.antiAlias,
    builder: (BuildContext context) =>
        PreviewControlsSheet(controller: controller),
  );
}

class PreviewControlsSheet extends StatelessWidget {
  const PreviewControlsSheet({super.key, required this.controller});

  final PreviewController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (BuildContext context, Widget? _) {
        final ColorScheme cs = Theme.of(context).colorScheme;
        final bool r18 = controller.r18Enabled;
        return SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: cs.outlineVariant,
                      borderRadius: BorderRadius.circular(PlazaRadius.pill),
                    ),
                  ),
                ),
                const SizedBox(height: PlazaSpace.sm),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        '预览控制',
                        style: PlazaType.screenTitle(context),
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.of(context).maybePop(),
                      tooltip: '关闭预览控制',
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(right: PlazaSpace.xxl),
                  child: Text(
                    '只在这里调整演示状态，产品界面里不会出现这些选项。',
                    style: PlazaType.bodySmall(context),
                  ),
                ),
                const SizedBox(height: PlazaSpace.lg),
                const _SheetLabel(text: '页面状态'),
                const SizedBox(height: PlazaSpace.xxs),
                Wrap(
                  spacing: PlazaSpace.sm,
                  runSpacing: 0,
                  children: <Widget>[
                    for (final PlazaFeedStatus status in PlazaFeedStatus.values)
                      _StatusChoice(
                        key: ValueKey<String>('preview-state-${status.name}'),
                        status: status,
                        selected: controller.feedStatus == status,
                        onTap: () => controller.setFeedStatus(status),
                      ),
                  ],
                ),
                const SizedBox(height: PlazaSpace.md),
                const _SheetLabel(text: '浏览设置'),
                const SizedBox(height: PlazaSpace.sm),
                Container(
                  decoration: BoxDecoration(
                    color: cs.surfaceContainer,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: cs.outlineVariant),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      SwitchListTile(
                        value: r18,
                        onChanged: controller.setR18Enabled,
                        contentPadding: const EdgeInsets.fromLTRB(14, 2, 8, 2),
                        title: Text(
                          'R18 档',
                          style: PlazaType.body(context).copyWith(
                            fontWeight: FontWeight.w600,
                            height: 1.3,
                          ),
                        ),
                        subtitle: Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            r18
                                ? '开启：广场显示「全年龄 | R18」两档，默认停在当前档位'
                                : '已关闭：只保留全年龄，不请求也不显示 R18 档',
                            style: PlazaType.bodySmall(context)
                                .copyWith(fontSize: 12, height: 1.45),
                          ),
                        ),
                      ),
                      Divider(
                        height: 1,
                        indent: 14,
                        endIndent: 14,
                        color: cs.outlineVariant,
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(14, 11, 14, 13),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Row(
                              children: <Widget>[
                                Text(
                                  '当前档位',
                                  style: PlazaType.action(context).copyWith(
                                    color: cs.onSurface,
                                    fontSize: 13,
                                  ),
                                ),
                                const Spacer(),
                                Text(
                                  r18 ? '随时切换' : 'R18 关闭时不可用',
                                  style: PlazaType.meta(context),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            PlazaSegmentedTabs<ShareShelf>(
                              segments: const <PlazaSegment<ShareShelf>>[
                                PlazaSegment<ShareShelf>(
                                  value: ShareShelf.allAges,
                                  label: '全年龄',
                                  key: ValueKey<String>(
                                    'preview-shelf-all-ages',
                                  ),
                                ),
                                PlazaSegment<ShareShelf>(
                                  value: ShareShelf.r18,
                                  label: 'R18',
                                  key: ValueKey<String>('preview-shelf-r18'),
                                ),
                              ],
                              selected: controller.shelf,
                              enabled: r18,
                              onChanged: controller.setShelf,
                              semanticGroupLabel: '预览当前档位',
                            ),
                          ],
                        ),
                      ),
                      Divider(
                        height: 1,
                        indent: 14,
                        endIndent: 14,
                        color: cs.outlineVariant,
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(14, 11, 14, 13),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Row(
                              children: <Widget>[
                                Text(
                                  '外观',
                                  style: PlazaType.action(context).copyWith(
                                    color: cs.onSurface,
                                    fontSize: 13,
                                  ),
                                ),
                                const Spacer(),
                                Text(
                                  controller.dark ? '深色纸面' : '浅色纸面',
                                  style: PlazaType.meta(context),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            PlazaSegmentedTabs<bool>(
                              segments: const <PlazaSegment<bool>>[
                                PlazaSegment<bool>(
                                  value: false,
                                  label: '浅色',
                                  key: ValueKey<String>('preview-theme-light'),
                                ),
                                PlazaSegment<bool>(
                                  value: true,
                                  label: '深色',
                                  key: ValueKey<String>('preview-theme-dark'),
                                ),
                              ],
                              selected: controller.dark,
                              onChanged: controller.setDark,
                              semanticGroupLabel: '预览外观主题',
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: PlazaSpace.md),
                Container(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainer,
                    borderRadius: BorderRadius.circular(PlazaRadius.field),
                    border: Border.all(
                      color: cs.outlineVariant.withValues(alpha: 0.85),
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Padding(
                        padding: const EdgeInsets.only(top: 1),
                        child: Icon(
                          Icons.info_outline_rounded,
                          size: 16,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '关闭 R18 后，广场不显示 R18 档，也不请求或渲染任何 R18 清单。全年龄档只呈现安全条目。',
                          style: PlazaType.bodySmall(context)
                              .copyWith(fontSize: 12, height: 1.5),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: PlazaSpace.lg),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: controller.resetDemoData,
                        icon: const Icon(Icons.restart_alt_rounded, size: 18),
                        label: const Text(
                          '重置演示数据',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(0, 48),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton(
                        onPressed: () => Navigator.of(context).maybePop(),
                        child: const Text('完成'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: PlazaSpace.sm),
                Text(
                  '长按广场标题「广场」可再次打开这里。',
                  textAlign: TextAlign.center,
                  style: PlazaType.meta(context),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _SheetLabel extends StatelessWidget {
  const _SheetLabel({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: PlazaType.eyebrow(
        context,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ).copyWith(fontSize: 12, letterSpacing: 0.5),
    );
  }
}

class _StatusChoice extends StatelessWidget {
  const _StatusChoice({
    super.key,
    required this.status,
    required this.selected,
    required this.onTap,
  });

  final PlazaFeedStatus status;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      label: '页面状态：${status.label}',
      onTap: onTap,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: SizedBox(
          height: 48,
          child: Center(
            // widthFactor: 1 —— Wrap 给的是松约束，默认 Center 会撑满整行，
            // 5 个状态各占一行（240 高）把「完成」挤出窄屏首屏。
            widthFactor: 1,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              // 不设 height/alignment：胶囊自身收缩到文字宽（36 高由
              // 12px × 1.25 行高 + 上下各 10.5 padding 组成），不抢占整行。
              padding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 10.5,
              ),
              decoration: BoxDecoration(
                color: selected ? cs.primary : cs.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(PlazaRadius.pill),
                border: Border.all(
                  color: selected
                      ? cs.primary
                      : cs.outlineVariant.withValues(alpha: 0.7),
                ),
              ),
              child: Text(
                status.label,
                maxLines: 1,
                style: PlazaType.badge(
                  context,
                  color: selected ? cs.onPrimary : cs.onSurfaceVariant,
                ).copyWith(
                  fontSize: 12,
                  height: 1.25,
                  fontWeight:
                      selected ? FontWeight.w600 : FontWeight.w500,
                  letterSpacing: 0.1,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
