/// 分享清单编辑/草稿页 · 「内容分级」区块。
///
/// 复用主稿的 [PlazaSegmentedTabs]（40 高轨道 / 48 高可点区 / 弹簧切换）做
/// `全年龄 | R18` 两档；下方是分级说明与实时统计条——切换后两档可见条数与
/// 发布类型立刻更新，过滤后 0 条时就地提示「只会落在 R18 档」。
library;

import 'package:flutter/material.dart';

import '../models.dart';
import '../tokens.dart';
import 'editor_models.dart';
import 'editor_style.dart';
import 'plaza_segmented_tabs.dart';

class EditorRatingSection extends StatelessWidget {
  const EditorRatingSection({
    super.key,
    required this.rating,
    required this.onChanged,
    required this.visibility,
    this.enabled = true,
  });

  final ShareShelf rating;
  final ValueChanged<ShareShelf> onChanged;
  final EditorVisibility visibility;

  /// 编辑他人清单时为 false：开关置灰、不可点击（仍展示当前分级与可见统计）。
  final bool enabled;

  String get _helper {
    if (rating == ShareShelf.r18) {
      return 'R18：整份清单只进 R18 档，包括其中的全年龄条目；全年龄档不会出现。';
    }
    return '全年龄：自动过滤仅 R18 条目；过滤后 0 条时，整份清单只会落在 R18 档。';
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final PlazaTierColors tier = PlazaTierColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const EditorSectionHeader(title: '内容分级', trailing: '决定发布后的可见范围'),
        const SizedBox(height: 10),
        Container(
          padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
          decoration: BoxDecoration(
            color: cs.surfaceContainerLow,
            borderRadius: BorderRadius.circular(PlazaRadius.card),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              SizedBox(
                width: 176,
                child: PlazaSegmentedTabs<ShareShelf>(
                  segments: <PlazaSegment<ShareShelf>>[
                    PlazaSegment<ShareShelf>(
                      value: ShareShelf.allAges,
                      label: '全年龄',
                      key: const ValueKey<String>('editor-rating-all-ages'),
                      tone: tier.allAges,
                    ),
                    PlazaSegment<ShareShelf>(
                      value: ShareShelf.r18,
                      label: 'R18',
                      key: const ValueKey<String>('editor-rating-r18'),
                      tone: tier.r18,
                    ),
                  ],
                  selected: rating,
                  onChanged: onChanged,
                  enabled: enabled,
                  semanticGroupLabel: '内容分级',
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _helper,
                key: const ValueKey<String>('editor-rating-helper'),
                style: PlazaType.bodySmall(context).copyWith(
                  fontSize: 12.5,
                  height: 1.55,
                ),
              ),
              const SizedBox(height: 12),
              EditorVisibilityStats(visibility: visibility),
            ],
          ),
        ),
      ],
    );
  }
}

/// 实时统计条：主文案给两档可见条数，辅助文案解释口径 / 警告落档。
///
/// 配色只承担语义：
/// * 全年龄且有安全条目 → `secondaryContainer`；
/// * 全年龄过滤后 0 条（会落 R18 档）→ `tertiaryContainer` 温和提醒；
/// * R18 模式 / 还没有条目 → `surfaceContainerHighest` 的中性纸面。
class EditorVisibilityStats extends StatelessWidget {
  const EditorVisibilityStats({super.key, required this.visibility});

  final EditorVisibility visibility;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool r18 = visibility.rating == ShareShelf.r18;
    final bool warning = visibility.allAgesZeroWarning;
    final bool empty = !visibility.hasItems;

    final Color background;
    final Color foreground;
    final IconData icon;
    if (warning) {
      background = cs.tertiaryContainer;
      foreground = cs.onTertiaryContainer;
      icon = Icons.info_outline_rounded;
    } else if (r18) {
      background = cs.surfaceContainerHighest;
      foreground = cs.onSurface;
      icon = Icons.lock_outline_rounded;
    } else if (empty) {
      background = cs.surfaceContainerHighest;
      foreground = cs.onSurface;
      icon = Icons.inbox_outlined;
    } else {
      background = cs.secondaryContainer;
      foreground = cs.onSecondaryContainer;
      icon = Icons.visibility_outlined;
    }

    return Container(
      key: const ValueKey<String>('editor-stats'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(PlazaRadius.row),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 16, color: foreground),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  visibility.statsLine,
                  key: const ValueKey<String>('editor-stats-line'),
                  style: PlazaType.body(context, color: foreground).copyWith(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  visibility.statsNote,
                  key: const ValueKey<String>('editor-stats-note'),
                  style: PlazaType.bodySmall(
                    context,
                    color: foreground,
                  ).copyWith(fontSize: 11.5, height: 1.45),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
