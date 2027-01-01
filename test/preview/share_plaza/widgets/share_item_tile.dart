/// 清单详情里的「漫画条目卡」—— 按「已下载」页 `DownloadedComicTile` 详细档
/// 的整卡观感在独立设计稿里本地复刻（生产接入时直接换成真实组件）。
///
/// 版式（参考已下载详细档）：左封面 100.64×148（148×0.68，圆角 8、底色
/// secondaryContainer）+ 16 间距 + 右侧信息列（标题 14 w500 最多 2 行、作者
/// 小字、作品/来源标签换行、单行自定义标签、底部「第 N 条」+ 安全角标）。
/// 整卡可点（≥48）、无序号、无 chevron、无内联展开；打开时整卡有浅紫选中底
/// （surfaceContainerHigh）。点击后由详情页弹大面积详情 sheet。
///
/// 标签规则（用户 R3 追加要求）：
/// * 作品/来源标签区：`[类别, 来源]` 两个 chip，Wrap 可占两行；
/// * 自定义标签独立一行、**不换行、最多 3 个**；按可用宽度只放完整 chip，放不
///   下的不展示；有未展示时行尾 `+剩余数`（剩余数 = item.labels 未展示数量）；
///   某个标签过长时可在 chip 内省略，但 `+N` 保留。全部自定义标签在详情 sheet
///   的「自定义标签」分组里完整展示。
///
/// 可见性：调用方（详情页）只把 `list.visibleItems(shelf)` 的条目传进来；全年龄
/// 档永远不会渲染 R18 条目。
library;

import 'package:flutter/material.dart';

import '../models.dart';
import '../tokens.dart';
import 'cover_art.dart';

/// 与已下载详细档一致的封面尺寸（148 × 0.68）与行高基准。
const double kShareItemCoverHeight = 148;
const double kShareItemCoverWidth = 100.64;

/// 作品标签默认最多显示几行（与设置页「标签显示行数」默认值一致：2 行）。
///
/// 正式实现由设置页传入（2 / 3 / 不限）；预览中用默认 2 行，[ShareItemTile]
/// 的 `workTagRows` 可覆盖，便于后续接设置。
const int kShareWorkTagRowsDefault = 2;

/// 安全角标：全年龄 / 仅 R18（对应已下载卡右下角的小 badge）。
class ShareItemSafetyBadge extends StatelessWidget {
  const ShareItemSafetyBadge({
    super.key,
    required this.safe,
    this.large = false,
  });

  final bool safe;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Color background = safe ? cs.secondaryContainer : cs.errorContainer;
    final Color foreground =
        safe ? cs.onSecondaryContainer : cs.onErrorContainer;
    final IconData icon =
        safe ? Icons.shield_outlined : Icons.lock_outline_rounded;
    return Container(
      height: large ? 24 : 22,
      padding: EdgeInsets.only(left: large ? 7 : 6, right: large ? 8 : 7),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(PlazaRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(icon, size: large ? 12 : 11, color: foreground),
          const SizedBox(width: 3),
          Text(
            safe ? '全年龄' : '仅 R18',
            maxLines: 1,
            style: PlazaType.badge(
              context,
              color: foreground,
            ).copyWith(fontSize: large ? 11 : 10.5),
          ),
        ],
      ),
    );
  }
}

/// 来源小徽标（禁漫 / NHentai / Pixiv / Komiic / E-Hentai 等）。
///
/// 对应已下载 / 本地收藏卡片右下角的来源 badge；安全级别不在这里展示
/// （只在条目详情 sheet 中保留）。
class ShareItemSourceBadge extends StatelessWidget {
  const ShareItemSourceBadge({super.key, required this.sourceName});

  final String sourceName;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      height: 22,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: cs.secondaryContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            sourceName,
            maxLines: 1,
            style: PlazaType.badge(
              context,
              color: cs.onSecondaryContainer,
            ).copyWith(fontSize: 10.5, fontWeight: FontWeight.w500),
          ),
        ],
      ),
    );
  }
}

/// 条目标签胶囊：`tonal` = 来源/类别（淡紫容器），否则为自定义标签（中性容器）。
/// 传入 # 已写进 [label]（自定义标签显示 `#标签`）。[maxWidth] 用于单行自定义
/// 标签里对超长标签做 chip 内省略（`+N` 仍需保留）。
class ShareItemTagChip extends StatelessWidget {
  const ShareItemTagChip({
    super.key,
    required this.label,
    this.tonal = false,
    this.fontSize = 12,
    this.maxWidth,
  });

  final String label;
  final bool tonal;
  final double fontSize;
  final double? maxWidth;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Color background =
        tonal ? cs.secondaryContainer : cs.surfaceContainerHighest;
    final Color foreground =
        tonal ? cs.onSecondaryContainer : cs.onSurfaceVariant;
    final Widget chip = Container(
      // 对齐本地收藏页 ComicTagChip 的小号规格：字 12、左右 3、上 1 下 3、
      // 圆角 8；比 R4 初版的 8/4 + 胶囊小一圈。
      padding: const EdgeInsets.fromLTRB(3, 1, 3, 3),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        softWrap: false,
        style: PlazaType.tag(context, color: foreground).copyWith(
          fontSize: fontSize,
          height: 1.25,
        ),
      ),
    );
    if (maxWidth == null) return chip;
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth!),
      child: chip,
    );
  }
}

/// 一条漫画整卡。点击 → 详情页弹 sheet（[onTap]）。
class ShareItemTile extends StatelessWidget {
  const ShareItemTile({
    super.key,
    required this.index,
    required this.item,
    required this.selected,
    required this.onTap,
    this.onLongPress,
    this.selectionMode = false,
    this.selectionSelected = false,
    this.workTagRows = kShareWorkTagRowsDefault,
    this.locallyDownloaded = false,
  });

  /// 当前档位可见列表里的下标（0 起；仅作「第 N 条」与 key）。
  final int index;
  final ShareItem item;

  /// 该条目的详情 sheet 是否正打开（打开时浅紫选中底）。
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  /// 多选态：点按切换选中、长按也切换；普通态点按开详情、长按进入多选。
  final bool selectionMode;
  final bool selectionSelected;

  /// 作品标签最多显示几行；默认 2（设置页「标签显示行数」）。
  final int workTagRows;

  /// 该条目是否在本机下载库中（来自本地下载库快照；命中即显示「已下载」）。
  final bool locallyDownloaded;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    final bool reduceMotion =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final String note = item.note.trim();
    final bool hasNote = note.isNotEmpty;
    final String footerPrimary = (item.sourceId?.trim().isNotEmpty ?? false)
        ? item.sourceId!.trim()
        : (item.sizeLabel?.trim() ?? '');
    final String sourceBadge = item.sourceName.trim().isNotEmpty
        ? item.sourceName.trim()
        : item.source;

    return Semantics(
      button: true,
      label: '${item.title}，作者 ${item.author}，来源 $sourceBadge，'
          '${item.safe ? '全年龄' : '仅 R18'}${hasNote ? '，有备注' : ''}'
          '${locallyDownloaded ? '，已下载' : ''}'
          '${selectionMode && selectionSelected ? '，已选中' : ''}',
      hint: selectionMode
          ? (selectionSelected ? '已选中，点按取消' : '点按选择')
          : '查看漫画详情、标签与备注',
      selected: selectionMode ? selectionSelected : null,
      onTap: onTap,
      excludeSemantics: true,
      child: AnimatedContainer(
        duration:
            reduceMotion ? Duration.zero : const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        margin: const EdgeInsets.only(bottom: 4),
        decoration: BoxDecoration(
          color: selected ? cs.surfaceContainerHigh : Colors.transparent,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Material(
          type: MaterialType.transparency,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          child: InkWell(
            key: ValueKey<String>('detail-item-$index'),
            onTap: onTap,
            onLongPress: onLongPress,
            borderRadius: BorderRadius.circular(14),
            child: LayoutBuilder(
              builder: (BuildContext context, BoxConstraints constraints) {
                // IntrinsicHeight 需要子树的 intrinsic 高度，而 LayoutBuilder
                // 不支持 intrinsic 查询；必须在 IntrinsicHeight 之外算出右侧
                // 信息列宽度，再传给单行自定义标签行（内部用 TextPainter 量宽）。
                final double labelsWidth =
                    (constraints.maxWidth - kShareItemCoverWidth - 16)
                        .clamp(0.0, double.infinity);
                final List<String> workTags = <String>[
                  item.tag,
                  ...item.sourceTags,
                ];
                final List<String> visibleWorkTags = _visibleWorkTags(
                  context,
                  workTags,
                  labelsWidth,
                  workTagRows,
                );
                final Widget footerPrimaryText = Text(
                  footerPrimary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      (theme.textTheme.bodySmall ?? const TextStyle()).copyWith(
                    fontSize: 12.5,
                    fontWeight: item.sourceId != null
                        ? FontWeight.w600
                        : FontWeight.w400,
                    height: 1.3,
                    color: cs.onSurface,
                  ),
                );
                final List<Widget> footerBadges = <Widget>[
                  if (hasNote)
                    Tooltip(
                      message: '发布者写了备注',
                      child: Icon(
                        Icons.sticky_note_2_outlined,
                        size: 15,
                        color: cs.onSurfaceVariant.withValues(alpha: 0.70),
                      ),
                    ),
                  if (sourceBadge.isNotEmpty)
                    ShareItemSourceBadge(
                      key: ValueKey<String>('detail-item-source-badge-$index'),
                      sourceName: sourceBadge,
                    ),
                  if (locallyDownloaded) _DownloadedBadge(index: index),
                ];
                // 窄列时底栏改两行：来源 ID 一行，徽标右对齐在下一行（Wrap）；
                // 够宽时保持 ID 左、备注/来源/已下载都在右的同一条底栏。
                final bool stackFooter = labelsWidth < 180;
                return Padding(
                  padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
                  child: IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        Align(
                          alignment: Alignment.topLeft,
                          child: Container(
                            width: kShareItemCoverWidth,
                            height: kShareItemCoverHeight,
                            decoration: BoxDecoration(
                              color: cs.secondaryContainer,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: CoverArt(
                              motif: item.motif,
                              glyph: coverGlyphFor(item.title),
                              width: kShareItemCoverWidth,
                              height: kShareItemCoverHeight,
                              borderRadius: 8,
                            ),
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(
                                item.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: (theme.textTheme.titleMedium ??
                                        const TextStyle())
                                    .copyWith(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w500,
                                  height: 1.34,
                                  color: cs.onSurface,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                item.author,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: (theme.textTheme.bodySmall ??
                                        const TextStyle())
                                    .copyWith(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w400,
                                  height: 1.3,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(height: 6),
                              // 作品标签区（类别 + 来源作品标签，默认最多 2 行，
                              // 超出该行数的标签不展示；行数由设置页控制）。
                              //「本地收藏/在线收藏」不再混进标签——来源在右下角。
                              Wrap(
                                spacing: 4,
                                runSpacing: 3,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: <Widget>[
                                  for (int i = 0;
                                      i < visibleWorkTags.length;
                                      i++)
                                    ShareItemTagChip(
                                      label: visibleWorkTags[i],
                                      tonal: i == 0,
                                    ),
                                ],
                              ),
                              if (item.labels.isNotEmpty) ...<Widget>[
                                const SizedBox(height: 6),
                                _CustomLabelsLine(
                                  index: index,
                                  labels: item.labels,
                                  availableWidth: labelsWidth,
                                ),
                              ],
                              const Spacer(),
                              const SizedBox(height: 8),
                              if (stackFooter)
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: <Widget>[
                                    footerPrimaryText,
                                    const SizedBox(height: 4),
                                    Align(
                                      alignment: Alignment.centerRight,
                                      child: Wrap(
                                        alignment: WrapAlignment.end,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        spacing: 6,
                                        runSpacing: 4,
                                        children: footerBadges,
                                      ),
                                    ),
                                  ],
                                )
                              else
                                Row(
                                  children: <Widget>[
                                    Expanded(child: footerPrimaryText),
                                    if (footerBadges.isNotEmpty) ...<Widget>[
                                      const SizedBox(width: 6),
                                      Wrap(
                                        spacing: 6,
                                        runSpacing: 4,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        children: footerBadges,
                                      ),
                                    ],
                                  ],
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// 本地已下载小角标：与本地收藏页 `_ComicBadge` 同规格（padding 5/1/5/2、
/// 圆角 8、字号 10、无图标），放在卡片右下角、来源徽标右侧；点击仍是整卡去详情。
class _DownloadedBadge extends StatelessWidget {
  const _DownloadedBadge({required this.index});

  final int index;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      key: ValueKey<String>('detail-item-downloaded-$index'),
      padding: const EdgeInsets.fromLTRB(5, 1, 5, 2),
      decoration: BoxDecoration(
        color: cs.tertiaryContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        '已下载',
        maxLines: 1,
        style: TextStyle(
          fontSize: 10,
          color: cs.onTertiaryContainer,
        ),
      ),
    );
  }
}

/// 单行自定义标签：不换行、最多 3 个；按可用宽度只放完整 chip；有未展示时
/// 行尾 `+剩余数`。用 TextPainter 精确测宽（含 textScaler），避免靠裁剪糊弄。
class _CustomLabelsLine extends StatelessWidget {
  const _CustomLabelsLine({
    required this.index,
    required this.labels,
    required this.availableWidth,
  });

  final int index;
  final List<String> labels;

  /// 右侧信息列的可用宽度（由外层 LayoutBuilder 在 IntrinsicHeight 之外算好）。
  final double availableWidth;

  static const double _gap = 4;
  static const double _chipHorizontal = 3;
  static const double _moreHorizontal = 3;
  static const double _labelFontSize = 12;
  static const double _lineHeight = 22;

  double _textWidth(
    BuildContext context,
    String text, {
    required double fontSize,
    required FontWeight fontWeight,
  }) {
    // 必须与 [ShareItemTagChip] 实际使用的文字样式同源（PlazaType.tag），
    // 否则 labelMedium 继承的 letterSpacing 等差异会让单行测宽偏小并溢出。
    final TextStyle style = PlazaType.tag(context).copyWith(
      fontSize: fontSize,
      fontWeight: fontWeight,
      height: 1.25,
    );
    final TextPainter painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final double width = painter.width;
    painter.dispose();
    return width;
  }

  double _chipWidth(BuildContext context, String label) =>
      _textWidth(
        context,
        '#$label',
        fontSize: _labelFontSize,
        fontWeight: FontWeight.w500,
      ) +
      _chipHorizontal * 2 +
      8; // 保守余量：字体度量与真实渲染会有几像素差，宁可提前收进 +N

  double _moreChipWidth(BuildContext context, int remaining) =>
      _textWidth(
        context,
        '+$remaining',
        fontSize: _labelFontSize,
        fontWeight: FontWeight.w600,
      ) +
      _moreHorizontal * 2 +
      8;

  Widget _moreChip(BuildContext context, int remaining) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      key: ValueKey<String>('detail-item-custom-more-$index'),
      padding: const EdgeInsets.symmetric(horizontal: _moreHorizontal),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(PlazaRadius.pill),
      ),
      child: Text(
        '+$remaining',
        maxLines: 1,
        style: PlazaType.tag(
          context,
          color: cs.onSurfaceVariant,
        ).copyWith(fontSize: _labelFontSize, fontWeight: FontWeight.w600),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (labels.isEmpty) return const SizedBox.shrink();
    final int total = labels.length;
    final List<String> candidates = labels.take(3).toList(growable: false);
    final double available = availableWidth;
    final List<double> widths = <double>[
      for (final String label in candidates) _chipWidth(context, label),
    ];
    // 贪心：按顺序放入完整 chip；若下一个放不下（含为后续 +N 预留的空间）
    // 就停，剩余数量 = total - 已展示数（未展示包含后续所有标签）。
    int shown = 0;
    double used = 0;
    for (int i = 0; i < candidates.length; i++) {
      final int remainingAfter = total - (i + 1);
      double needed = used + (shown > 0 ? _gap : 0) + widths[i];
      if (remainingAfter > 0) {
        needed += _gap + _moreChipWidth(context, remainingAfter);
      }
      if (needed <= available) {
        used += (shown > 0 ? _gap : 0) + widths[i];
        shown = i + 1;
      } else {
        break;
      }
    }
    final int remaining = total - shown;
    final List<Widget> children = <Widget>[];
    if (shown == 0 && remaining > 0) {
      // 第一个标签就放不下：在 chip 内省略，但保留 +N（+剩余数 = total-1）。
      final int rest = total - 1;
      final double moreWidth = _moreChipWidth(context, rest);
      final double chipMax = available - moreWidth - _gap;
      if (chipMax >= 56) {
        children.add(
          ShareItemTagChip(
            label: '#${candidates[0]}',
            fontSize: _labelFontSize,
            maxWidth: chipMax,
          ),
        );
        children.add(const SizedBox(width: _gap));
        children.add(_moreChip(context, rest));
      } else {
        children.add(_moreChip(context, total));
      }
    } else {
      for (int i = 0; i < shown; i++) {
        if (i > 0) children.add(const SizedBox(width: _gap));
        children.add(
          ShareItemTagChip(
            label: '#${candidates[i]}',
            fontSize: _labelFontSize,
          ),
        );
      }
      if (remaining > 0) {
        if (children.isNotEmpty) children.add(const SizedBox(width: _gap));
        children.add(_moreChip(context, remaining));
      }
    }
    final Widget keyedLine = SizedBox(
      key: ValueKey<String>('detail-item-custom-labels-$index'),
      height: _lineHeight,
      child: Align(
        alignment: Alignment.centerLeft,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: children,
          ),
        ),
      ),
    );
    return keyedLine;
  }
}

/// 作品标签最多展示 [maxRows] 行；用 TextPainter 按与 chip 相同的字体测宽，
/// 只返回能放进这些行的前缀（放不下的不展示，不出现第 3 行）。
List<String> _visibleWorkTags(
  BuildContext context,
  List<String> tags,
  double maxWidth,
  int maxRows,
) {
  if (tags.isEmpty) return const <String>[];
  if (maxRows <= 0) return tags;
  if (!maxWidth.isFinite || maxWidth <= 0) return const <String>[];
  const double gap = 4;
  final int maxCount = tags.length;
  for (int count = maxCount; count >= 0; count--) {
    int row = 0;
    double used = 0;
    bool fits = true;
    for (int i = 0; i < count; i++) {
      final double chipWidth = _workTagChipWidth(context, tags[i]);
      double nextUsed = used == 0 ? chipWidth : used + gap + chipWidth;
      if (used > 0 && nextUsed > maxWidth) {
        row += 1;
        used = 0;
        nextUsed = chipWidth;
      }
      if (row >= maxRows) {
        fits = false;
        break;
      }
      used = nextUsed;
    }
    if (!fits) continue;
    return tags.sublist(0, count);
  }
  return const <String>[];
}

/// 作品标签 chip 的保守测宽（与 ShareItemTagChip 的样式/内边距一致，外加
/// 4px 余量，避免字体度量差把第 3 行挤出来）。
double _workTagChipWidth(BuildContext context, String tag) {
  final TextStyle style = PlazaType.tag(context).copyWith(
    fontSize: 12,
    fontWeight: FontWeight.w500,
    height: 1.25,
  );
  final TextPainter painter = TextPainter(
    text: TextSpan(text: tag, style: style),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
    maxLines: 1,
  )..layout();
  final double width = painter.width;
  painter.dispose();
  return width + 3 * 2 + 4;
}
