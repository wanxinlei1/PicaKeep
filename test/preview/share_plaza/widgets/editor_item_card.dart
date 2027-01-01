/// 分享清单编辑/草稿页 · 单条作品卡（可展开、可删、可排序、可编辑标签）。
///
/// 折叠态：左侧拖动柄 + 示意封面 + 标题/作者·来源/安全态 chip；右侧竖排
/// 轻量文字「展开卡片」与删除，不再占一整行；整块摘要区都可点按展开 / 收起。
/// 展开态：露出不可改的来源标签（类别 / 来源）与可增删的自定义标签
/// （≤3 个、每个 ≤24 字，点 + 从带推荐的 sheet 添加）；底部「查看详情」打开
/// 条目详情。排序统一用左侧拖动柄按住拖动。
///
/// 拖动柄用 [ReorderableDragStartListener]（按住即拖）；可点区均 ≥48。展开
/// 动画 240ms 与主稿卡片一致，展开后自动把卡片顶部滚入视口。
library;

import 'package:flutter/material.dart';

import '../tokens.dart';
import 'cover_art.dart';
import 'editor_item_label_sheet.dart';
import 'editor_models.dart';
import 'editor_style.dart';
import 'plaza_feedback.dart';

class EditorItemCard extends StatefulWidget {
  const EditorItemCard({
    super.key,
    required this.item,
    required this.index,
    required this.total,
    required this.expanded,
    required this.onToggleExpanded,
    required this.onDelete,
    required this.onViewDetail,
    required this.onAddLabel,
    required this.onRemoveLabel,
  });

  final EditorItem item;
  final int index;
  final int total;
  final bool expanded;
  final VoidCallback onToggleExpanded;
  final VoidCallback onDelete;
  final VoidCallback onViewDetail;

  /// 通过校验后的标签（已 trim）；父级负责写入并重建。
  final ValueChanged<String> onAddLabel;
  final ValueChanged<String> onRemoveLabel;

  @override
  State<EditorItemCard> createState() => _EditorItemCardState();
}

class _EditorItemCardState extends State<EditorItemCard> {
  void _handleToggle() {
    widget.onToggleExpanded();
    if (widget.expanded) return;
    // 与主稿 ShareListCard 一致：展开后把卡片顶部带入视口，避免「收起」被
    // 推到屏幕外。卡片顶部在展开动画里不动，对齐的是稳定锚点。
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      if (!mounted) return;
      final bool reduceMotion =
          MediaQuery.maybeDisableAnimationsOf(context) ?? false;
      Scrollable.ensureVisible(
        context,
        alignment: 0.06,
        duration: reduceMotion ? Duration.zero : editorExpandDuration,
        curve: Curves.easeOutCubic,
      );
    });
  }

  Future<void> _openAddLabelSheet() async {
    if (widget.item.labels.length >= editorMaxLabelsPerItem) {
      showPlazaMessage(context, '自定义标签已满 3 个，先移除一个吧');
      return;
    }
    final String? label = await showEditorItemLabelSheet(
      context,
      existing: widget.item.labels,
    );
    if (!mounted || label == null) return;
    widget.onAddLabel(label);
  }

  TextStyle _miniTitle(BuildContext context) => PlazaType.meta(
        context,
        color: Theme.of(context).colorScheme.onSurface,
        fontWeight: FontWeight.w600,
      ).copyWith(fontSize: 12, height: 1.3);

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final EditorItem item = widget.item;
    final bool reduceMotion =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final Duration expandDuration =
        reduceMotion ? Duration.zero : editorExpandDuration;

    return Material(
      color: cs.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(PlazaRadius.card),
        side: BorderSide(color: cs.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          InkWell(
            key: ValueKey<String>('editor-item-toggle-${item.uid}'),
            onTap: _handleToggle,
            borderRadius: BorderRadius.circular(PlazaRadius.card),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: <Widget>[
                  _buildDragHandle(context),
                  CoverArt(
                    motif: item.item.motif,
                    glyph: coverGlyphFor(item.title),
                    width: 42,
                    height: 56,
                    borderRadius: 8,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          item.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: PlazaType.itemTitle(context).copyWith(
                            fontSize: 15,
                            height: 1.3,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${item.item.author} · ${item.item.source}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              PlazaType.meta(context).copyWith(fontSize: 11.5),
                        ),
                        const SizedBox(height: 5),
                        EditorSafetyChip(safe: item.safe),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      TextButton(
                        key: ValueKey<String>(
                          'editor-item-expand-${item.uid}',
                        ),
                        onPressed: _handleToggle,
                        style: TextButton.styleFrom(
                          foregroundColor: cs.primary,
                          minimumSize: const Size(64, 44),
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text(
                              widget.expanded ? '收起卡片' : '展开卡片',
                              style: const TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 1),
                            Icon(
                              widget.expanded
                                  ? Icons.expand_less_rounded
                                  : Icons.expand_more_rounded,
                              size: 17,
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        key: ValueKey<String>(
                          'editor-item-delete-${item.uid}',
                        ),
                        onPressed: widget.onDelete,
                        tooltip: '删除条目',
                        icon: Icon(
                          Icons.delete_outline_rounded,
                          size: 19,
                          color: cs.onSurfaceVariant,
                        ),
                        style: IconButton.styleFrom(
                          minimumSize: const Size(44, 44),
                          padding: EdgeInsets.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          AnimatedSize(
            duration: expandDuration,
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            clipBehavior: Clip.hardEdge,
            child: widget.expanded
                ? _buildExpanded(context)
                : const SizedBox(width: double.infinity, height: 0),
          ),
        ],
      ),
    );
  }

  Widget _buildDragHandle(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: '拖动排序：${widget.item.title}',
      hint: '按住并上下拖动，调整作品顺序',
      child: ExcludeSemantics(
        child: ReorderableDragStartListener(
          index: widget.index,
          child: SizedBox(
            key: ValueKey<String>('editor-item-drag-${widget.item.uid}'),
            width: 48,
            height: 48,
            child: Center(
              child: Icon(
                Icons.drag_indicator_rounded,
                size: 18,
                color: cs.onSurfaceVariant.withValues(alpha: 0.65),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildExpanded(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final EditorItem item = widget.item;

    return Container(
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(
          top: BorderSide(
            color: cs.outlineVariant.withValues(alpha: 0.55),
          ),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(14, 10, 12, 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // 来源标签与标签标题同一行，少一行留白，不再套“卡中卡”描边。
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Text('来源标签', style: _miniTitle(context)),
              EditorMetaPill(label: '类别 · ${item.item.tag}'),
              EditorMetaPill(label: '来源 · ${item.item.source}'),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: <Widget>[
              Text('自定义标签', style: _miniTitle(context)),
              const SizedBox(width: 6),
              Text(
                '${item.labels.length} / $editorMaxLabelsPerItem',
                key: ValueKey<String>('editor-label-count-${item.uid}'),
                style: PlazaType.meta(context).copyWith(fontSize: 11),
              ),
              const Spacer(),
              IconButton(
                key: ValueKey<String>('editor-label-add-${item.uid}'),
                tooltip: '添加自定义标签',
                onPressed: _openAddLabelSheet,
                icon: const Icon(Icons.add_rounded, size: 19),
                style: IconButton.styleFrom(
                  foregroundColor: cs.onSecondaryContainer,
                  backgroundColor: cs.secondaryContainer,
                  minimumSize: const Size(40, 40),
                  maximumSize: const Size(40, 40),
                  padding: EdgeInsets.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: const CircleBorder(),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          if (item.labels.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2, bottom: 4),
              child: Text(
                '还没有自定义标签。',
                style: PlazaType.meta(context).copyWith(fontSize: 11.5),
              ),
            )
          else
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: <Widget>[
                for (final String label in item.labels)
                  _RemovableLabelPill(
                    key: ValueKey<String>(
                      'editor-label-remove-${item.uid}-$label',
                    ),
                    label: label,
                    onRemove: () => widget.onRemoveLabel(label),
                  ),
              ],
            ),
          const SizedBox(height: 6),
          Divider(
            height: 1,
            thickness: 0.7,
            color: cs.outlineVariant.withValues(alpha: 0.6),
          ),
          // 查看详情不再缩在右下角：整行可点，左侧入口文字、右侧箭头。
          InkWell(
            key: ValueKey<String>('editor-item-detail-${item.uid}'),
            onTap: widget.onViewDetail,
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              height: 48,
              child: Row(
                children: <Widget>[
                  Icon(Icons.article_outlined, size: 16, color: cs.primary),
                  const SizedBox(width: 6),
                  Text(
                    '查看详情',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: cs.primary,
                    ),
                  ),
                  const Spacer(),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: cs.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 可移除的自定义标签胶囊：整枚胶囊都是点击区（48 高），点一下移除。
///
/// 视觉胶囊 30 高居中，命中区 48 高；长标签（最多 24 字）在胶囊内单行省略，
/// 不会把卡片撑破。`Tooltip` + `Semantics` 明确说出「移除标签 #xxx」。
class _RemovableLabelPill extends StatelessWidget {
  const _RemovableLabelPill({
    super.key,
    required this.label,
    required this.onRemove,
  });

  final String label;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: '移除标签 #$label',
      child: Tooltip(
        message: '移除标签 #$label',
        excludeFromSemantics: true,
        waitDuration: const Duration(milliseconds: 500),
        child: InkWell(
          onTap: onRemove,
          borderRadius: BorderRadius.circular(PlazaRadius.pill),
          child: SizedBox(
            height: 48,
            child: Center(
              widthFactor: 1,
              child: Container(
                height: 30,
                padding: const EdgeInsets.only(left: 10, right: 7),
                decoration: BoxDecoration(
                  color: cs.secondaryContainer,
                  borderRadius: BorderRadius.circular(PlazaRadius.pill),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Flexible(
                      child: Text(
                        '#$label',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: PlazaType.tag(
                          context,
                          color: cs.onSecondaryContainer,
                        ).copyWith(fontSize: 12, fontWeight: FontWeight.w500),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      Icons.close_rounded,
                      size: 13,
                      color: cs.onSecondaryContainer,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
