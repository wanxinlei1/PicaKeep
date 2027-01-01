/// 漫画条目详情：移动端大面积底部 sheet（初始约 86% 屏高、可上拉至 94%、
/// 可滚动/下拉关闭）；宽屏（逻辑宽 ≥ 720）改为右侧滑入面板（宽约 400、遮罩），
/// 同一套内容与底部动作。参考已下载条目详情（`DownloadedComicInfoView`）的
/// 移动 sheet / 宽屏侧栏分支，以及 `showLocalFolderCopySheet` 的把手与底栏气质。
///
/// 这是**浏览页**的条目详情：只查看与阅读，不提供编辑入口（编辑只从「我的
/// 清单」里自己的草稿 / 已发布进入）。遮罩 / 返回 / X 都只关面板。
///
/// 内容：大封面 + 标题/作者/来源·类别/第 N 条 + 安全徽标；「来源标签」分组；
/// 「自定义标签」分组（全部展示，不截断；>5 个时可展开/收起）；「清单备注」
/// （note 为空时整个区块隐藏）；底部固定「查看详情」+「阅读」两个 52 高按钮
/// （参考已下载条目 sheet）。关闭通过右上角 X、下滑/返回/遮罩。
///
/// 可见性：调用方只传当前档位可见的条目；全年龄档不会拿到 R18 条目，这里
/// 也不再二次过滤。所有数据都是 mock 内存态，不联网、不落盘。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models.dart';
import '../tokens.dart';
import 'cover_art.dart';
import 'share_item_tile.dart';

/// 宽屏阈值：逻辑宽 ≥ 720 时用右侧栏面板（而非底部 sheet）。
const double kShareItemDetailWideBreakpoint = 720;

/// 移动端底部 sheet 的初始 / 最小 / 最大高度比例（相对可用高度）。
const double kShareItemDetailSheetInitial = 0.86;
const double kShareItemDetailSheetMin = 0.50;
const double kShareItemDetailSheetMax = 0.94;

/// 条目 sheet 的底部动作：查看来源作品详情 / 进入阅读。
///
/// 设计预览不接真实来源详情与阅读器：由详情页收到动作后给「预览占位」提示；
/// 正式实现分别跳来源作品详情页与阅读页。
enum ShareItemDetailAction { viewDetail, read }

/// 打开一条漫画的详情（纯浏览，返回用户选择的操作；关闭返回 null）。
Future<ShareItemDetailAction?> showShareItemDetail(
  BuildContext context, {
  required ShareList list,
  required ShareShelf shelf,
  required int index,
  required ShareItem item,
}) async {
  final Size size = MediaQuery.sizeOf(context);
  final ColorScheme cs = Theme.of(context).colorScheme;
  final bool wide = size.width >= kShareItemDetailWideBreakpoint;

  if (wide) {
    final ShareItemDetailAction? result =
        await showGeneralDialog<ShareItemDetailAction>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭漫画详情',
      barrierColor: cs.scrim.withValues(alpha: 0.42),
      transitionDuration: const Duration(milliseconds: 220),
      pageBuilder: (
        BuildContext dialogContext,
        Animation<double> animation,
        Animation<double> secondaryAnimation,
      ) {
        return Align(
          alignment: Alignment.centerRight,
          child: Material(
            color: cs.surface,
            elevation: 0,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.horizontal(
                left: Radius.circular(20),
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: SizedBox(
              width: math.min(400, size.width * 0.86),
              height: double.infinity,
              child: SafeArea(
                left: false,
                child: _ShareItemDetailBody(
                  list: list,
                  shelf: shelf,
                  index: index,
                  item: item,
                  showHandle: false,
                ),
              ),
            ),
          ),
        );
      },
      transitionBuilder: (
        BuildContext context,
        Animation<double> animation,
        Animation<double> secondaryAnimation,
        Widget child,
      ) {
        return SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(1, 0),
            end: Offset.zero,
          ).animate(
            CurvedAnimation(
              parent: animation,
              curve: Curves.easeOutCubic,
              reverseCurve: Curves.easeInCubic,
            ),
          ),
          child: child,
        );
      },
    );
    return result;
  }

  final ShareItemDetailAction? result =
      await showModalBottomSheet<ShareItemDetailAction>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: cs.surface,
    barrierColor: cs.scrim.withValues(alpha: 0.42),
    constraints: const BoxConstraints(maxWidth: 640),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    clipBehavior: Clip.antiAlias,
    builder: (BuildContext sheetContext) => _DismissibleDraggableSheet(
      builder: (BuildContext context, ScrollController scrollController) =>
          _ShareItemDetailBody(
        list: list,
        shelf: shelf,
        index: index,
        item: item,
        scrollController: scrollController,
        showHandle: true,
      ),
    ),
  );
  return result;
}

/// 移动端可拖拽 sheet 容器：初始 86%、可上拉到 94%、可滚；拖到最小高度时
/// 自动关闭（`DraggableScrollableSheet` 只发通知，这里负责 pop 一次）。
class _DismissibleDraggableSheet extends StatefulWidget {
  const _DismissibleDraggableSheet({required this.builder});

  final Widget Function(BuildContext context, ScrollController scrollController)
      builder;

  @override
  State<_DismissibleDraggableSheet> createState() =>
      _DismissibleDraggableSheetState();
}

class _DismissibleDraggableSheetState
    extends State<_DismissibleDraggableSheet> {
  bool _closing = false;

  @override
  Widget build(BuildContext context) {
    return NotificationListener<DraggableScrollableNotification>(
      onNotification: (DraggableScrollableNotification notification) {
        // 拖到最小高度（从 0.86 一路下拉）→ 关闭；只触发一次，避免误 pop 下层。
        if (notification.extent <= notification.minExtent + 0.003) {
          if (!_closing) {
            _closing = true;
            WidgetsBinding.instance.addPostFrameCallback((Duration _) {
              if (!mounted) return;
              Navigator.of(context).maybePop(false);
            });
          }
        } else if (notification.extent > notification.minExtent + 0.02) {
          _closing = false;
        }
        return false;
      },
      child: DraggableScrollableSheet(
        initialChildSize: kShareItemDetailSheetInitial,
        minChildSize: kShareItemDetailSheetMin,
        maxChildSize: kShareItemDetailSheetMax,
        expand: false,
        builder: (
          BuildContext context,
          ScrollController scrollController,
        ) =>
            widget.builder(context, scrollController),
      ),
    );
  }
}

class _ShareItemDetailBody extends StatelessWidget {
  const _ShareItemDetailBody({
    required this.list,
    required this.shelf,
    required this.index,
    required this.item,
    this.scrollController,
    this.showHandle = false,
  });

  final ShareList list;
  final ShareShelf shelf;
  final int index;
  final ShareItem item;
  final ScrollController? scrollController;
  final bool showHandle;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String note = item.note.trim();
    void close() => Navigator.of(context).pop();
    void viewDetail() =>
        Navigator.of(context).pop(ShareItemDetailAction.viewDetail);
    void read() => Navigator.of(context).pop(ShareItemDetailAction.read);

    return KeyedSubtree(
      key: const ValueKey<String>('detail-item-sheet'),
      child: Column(
        children: <Widget>[
          Expanded(
            child: SingleChildScrollView(
              controller: scrollController,
              physics: const AlwaysScrollableScrollPhysics(),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  if (showHandle)
                    Padding(
                      padding: const EdgeInsets.only(top: 8, bottom: 2),
                      child: Center(
                        child: Container(
                          width: 36,
                          height: 4,
                          decoration: BoxDecoration(
                            color: cs.outlineVariant,
                            borderRadius:
                                BorderRadius.circular(PlazaRadius.pill),
                          ),
                        ),
                      ),
                    ),
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      showHandle ? 20 : 16,
                      showHandle ? 0 : 8,
                      8,
                      0,
                    ),
                    child: SizedBox(
                      height: 48,
                      child: Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              '漫画详情',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: PlazaType.sectionTitle(context),
                            ),
                          ),
                          IconButton(
                            key: const ValueKey<String>('detail-item-sheet-x'),
                            onPressed: close,
                            tooltip: '关闭漫画详情',
                            icon: const Icon(Icons.close_rounded),
                          ),
                        ],
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        _ItemHeader(
                          list: list,
                          shelf: shelf,
                          index: index,
                          item: item,
                        ),
                        const SizedBox(height: 18),
                        const _SectionLabel(text: '来源标签'),
                        const SizedBox(height: 6),
                        Wrap(
                          key: const ValueKey<String>(
                            'detail-item-sheet-source-tags',
                          ),
                          spacing: 6,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: <Widget>[
                            if (item.sourceName.isNotEmpty)
                              ShareItemTagChip(
                                label: item.sourceName,
                                tonal: true,
                                fontSize: 12,
                              ),
                            ShareItemTagChip(
                              label: item.source,
                              tonal: true,
                              fontSize: 12,
                            ),
                            ShareItemTagChip(
                              label: item.tag,
                              fontSize: 12,
                            ),
                            for (final String tag in item.sourceTags)
                              ShareItemTagChip(label: tag, fontSize: 12),
                            ShareItemTagChip(
                              label: item.safe ? '全年龄' : '仅 R18',
                              tonal: !item.safe,
                              fontSize: 12,
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        _CustomLabelsSection(item: item),
                        if (note.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 16),
                          const _SectionLabel(text: '清单备注'),
                          const SizedBox(height: 6),
                          Container(
                            key: const ValueKey<String>(
                              'detail-item-sheet-note',
                            ),
                            padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
                            decoration: BoxDecoration(
                              color: cs.surfaceContainerLow,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: cs.outlineVariant),
                            ),
                            child: Text(
                              note,
                              style: PlazaType.body(
                                context,
                                color: cs.onSurface,
                              ).copyWith(fontSize: 13.5, height: 1.7),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          _SheetActionBar(onViewDetail: viewDetail, onRead: read),
        ],
      ),
    );
  }
}

class _ItemHeader extends StatelessWidget {
  const _ItemHeader({
    required this.list,
    required this.shelf,
    required this.index,
    required this.item,
  });

  final ShareList list;
  final ShareShelf shelf;
  final int index;
  final ShareItem item;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Container(
          width: kShareItemCoverWidth,
          height: kShareItemCoverHeight,
          decoration: BoxDecoration(
            color: cs.secondaryContainer,
            borderRadius: BorderRadius.circular(10),
          ),
          clipBehavior: Clip.antiAlias,
          child: CoverArt(
            motif: item.motif,
            glyph: coverGlyphFor(item.title),
            width: kShareItemCoverWidth,
            height: kShareItemCoverHeight,
            borderRadius: 10,
          ),
        ),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              ShareItemSafetyBadge(safe: item.safe, large: true),
              const SizedBox(height: 8),
              Text(
                item.title,
                key: const ValueKey<String>('detail-item-sheet-title'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style:
                    (theme.textTheme.titleLarge ?? const TextStyle()).copyWith(
                  fontSize: 19,
                  fontWeight: FontWeight.w700,
                  height: 1.3,
                  letterSpacing: 0.1,
                  color: cs.onSurface,
                ),
              ),
              const SizedBox(height: 8),
              _IconLine(
                icon: Icons.person_outline_rounded,
                text: item.author,
                strong: true,
              ),
              const SizedBox(height: 4),
              _IconLine(
                icon: Icons.inventory_2_outlined,
                text:
                    '${item.sourceName.isNotEmpty ? item.sourceName : item.source} · ${item.tag}',
              ),
              const SizedBox(height: 4),
              Text(
                '第 ${index + 1} 条 · ${shelf.label}档 · 来自「${list.title}」',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PlazaType.meta(context).copyWith(fontSize: 11.5),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _IconLine extends StatelessWidget {
  const _IconLine({
    required this.icon,
    required this.text,
    this.strong = false,
  });

  final IconData icon;
  final String text;
  final bool strong;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Row(
      children: <Widget>[
        Icon(icon, size: 14, color: cs.onSurfaceVariant),
        const SizedBox(width: 4),
        Expanded(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: PlazaType.meta(
              context,
              color: strong ? cs.onSurface : cs.onSurfaceVariant,
              fontWeight: strong ? FontWeight.w500 : FontWeight.w400,
            ).copyWith(fontSize: 12.5),
          ),
        ),
      ],
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: PlazaType.eyebrow(
        context,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ).copyWith(fontSize: 11.5, letterSpacing: 0.6),
    );
  }
}

/// 自定义标签：全部展示；超过 5 个时先收 5 个，可展开/收起（按钮 ≥48）。
class _CustomLabelsSection extends StatefulWidget {
  const _CustomLabelsSection({required this.item});

  final ShareItem item;

  @override
  State<_CustomLabelsSection> createState() => _CustomLabelsSectionState();
}

class _CustomLabelsSectionState extends State<_CustomLabelsSection> {
  static const int _collapsedCount = 5;
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final List<String> labels = widget.item.labels;
    final bool collapsible = labels.length > _collapsedCount;
    final Iterable<String> shown =
        collapsible && !_expanded ? labels.take(_collapsedCount) : labels;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const _SectionLabel(text: '自定义标签'),
        const SizedBox(height: 6),
        if (labels.isEmpty)
          Padding(
            key: const ValueKey<String>('detail-item-sheet-custom-labels'),
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Text(
              '暂无自定义标签',
              style: PlazaType.bodySmall(context).copyWith(fontSize: 12.5),
            ),
          )
        else ...<Widget>[
          Wrap(
            key: const ValueKey<String>('detail-item-sheet-custom-labels'),
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              for (final String label in shown)
                ShareItemTagChip(label: '#$label', fontSize: 12),
            ],
          ),
          if (collapsible)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: const ValueKey<String>('detail-item-tag-expand'),
                onPressed: () => setState(() => _expanded = !_expanded),
                style: TextButton.styleFrom(
                  minimumSize: const Size(48, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  foregroundColor: cs.primary,
                  textStyle: PlazaType.action(context, color: cs.primary),
                ),
                child: Text(
                  _expanded ? '收起标签' : '展开全部标签（共 ${labels.length} 个）',
                ),
              ),
            ),
        ],
      ],
    );
  }
}

class _SheetActionBar extends StatelessWidget {
  const _SheetActionBar({
    required this.onViewDetail,
    required this.onRead,
  });

  final VoidCallback onViewDetail;
  final VoidCallback onRead;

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
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: SizedBox(
                    height: 52,
                    child: FilledButton.tonal(
                      key: const ValueKey<String>(
                        'detail-item-sheet-view-detail',
                      ),
                      onPressed: onViewDetail,
                      child: const Text('查看详情'),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: SizedBox(
                    height: 52,
                    child: FilledButton(
                      key: const ValueKey<String>('detail-item-sheet-read'),
                      onPressed: onRead,
                      child: const Text('阅读'),
                    ),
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
