/// 分享清单卡片 —— 「藏书票 / 索引卡」主视觉。
///
/// 广场卡片只承担摘要与入口两件事：左侧三张自绘小封面叠成书堆，右侧
/// 「大标题 + 档位/标签 + 作者/时间」。整张卡是一个可点区，点击
/// 进详情；条目、来源与备注都在详情页阅读，卡片不再展开内页，也不再持有
/// 展开状态，也不再有底部「查看清单」整行。
///
/// 可见性：所有内容都从 [ShareList.visibleItems] 取（全年龄档已过滤），
/// 标题区只显示 [ShareList.visibleCount]，全年龄档绝不出现 R18 条目、封面
/// 或隐藏条数。
library;

import 'package:flutter/material.dart';

import '../models.dart';
import '../tokens.dart';
import 'cover_art.dart';
import 'list_admin_flag_badges.dart';
import 'shelf_badge.dart';

class ShareListCard extends StatelessWidget {
  const ShareListCard({
    super.key,
    required this.list,
    required this.shelf,
    required this.onOpenDetail,
  });

  final ShareList list;
  final ShareShelf shelf;

  /// 整张卡只有一个动作：进入清单详情。
  final VoidCallback onOpenDetail;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final List<ShareItem> visible = list.visibleItems(shelf);
    final int count = list.visibleCount(shelf);

    return Semantics(
      button: true,
      label: '${list.title}，${list.author.nickname} 的清单，共 $count 条',
      hint: '查看清单详情',
      onTap: onOpenDetail,
      excludeSemantics: true,
      child: Material(
        color: cs.surfaceContainer,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(PlazaRadius.card),
          side: BorderSide(color: cs.outlineVariant),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onOpenDetail,
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final bool narrow = constraints.maxWidth < 330;
              final double horizontalPadding = narrow ? 14 : PlazaSpace.lg;
              final double deckWidth = narrow ? 76 : 88;
              final double gap = narrow ? 10 : 14;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  // ── 摘要区：书堆封面 + 索引信息 ────────────────────────
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      horizontalPadding,
                      horizontalPadding,
                      horizontalPadding,
                      horizontalPadding,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Stack(
                          clipBehavior: Clip.none,
                          children: <Widget>[
                            CoverDeck(items: visible, width: deckWidth),
                            // 条数角标压在封面左上角（原眉题「清单 · N 条」取消）。
                            Positioned(
                              left: -6,
                              top: -6,
                              child: _ListCountBadge(
                                key: ValueKey<String>(
                                  'share-card-count-${list.id}',
                                ),
                                count: count,
                              ),
                            ),
                          ],
                        ),
                        SizedBox(width: gap),
                        Expanded(
                          child: _CardHeader(
                            list: list,
                            shelf: shelf,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// 右侧索引信息：标题（固定占 2 行高度，最多 2 行）+ 档位/标签行 +
/// 作者/更新时间；短标题也会空出第二行，保证各卡片下方各行对齐。
class _CardHeader extends StatelessWidget {
  const _CardHeader({
    required this.list,
    required this.shelf,
  });

  final ShareList list;
  final ShareShelf shelf;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final TextStyle titleStyle = PlazaType.cardTitle(context);
    // 无论标题是否占满两行，都给标题区预留两行高度；文字缩放时同步缩放。
    final double reservedTitleHeight = MediaQuery.textScalerOf(context).scale(
          (titleStyle.fontSize ?? 17) * (titleStyle.height ?? 1.36),
        ) *
        2;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        ConstrainedBox(
          constraints: BoxConstraints(minHeight: reservedTitleHeight),
          child: Text(
            list.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: titleStyle,
          ),
        ),
        const SizedBox(height: PlazaSpace.sm),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            ShelfBadge(list: list, shelf: shelf),
            ListAdminFlagBadges(listId: list.id),
            for (final String tag in list.tags.take(2)) TagPill(label: '#$tag'),
          ],
        ),
        const SizedBox(height: PlazaSpace.sm),
        Row(
          children: <Widget>[
            AuthorAvatar(author: list.author, size: 20),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                list.author.nickname,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PlazaType.meta(
                  context,
                  color: cs.onSurface,
                  fontWeight: FontWeight.w600,
                ).copyWith(fontSize: 12.5),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              list.updatedLabel,
              maxLines: 1,
              style: PlazaType.meta(context),
            ),
          ],
        ),
      ],
    );
  }
}

/// 条数角标：叠在封面左上角，像小标签/角标（原「清单 · N 条」眉题取消）。
class _ListCountBadge extends StatelessWidget {
  const _ListCountBadge({super.key, required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      height: 24,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: cs.primaryContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.pill),
        border: Border.all(color: cs.primary.withValues(alpha: 0.22)),
      ),
      alignment: Alignment.center,
      child: Text(
        '$count 条',
        maxLines: 1,
        style: PlazaType.badge(
          context,
          color: cs.onPrimaryContainer,
        ).copyWith(fontSize: 11.5, fontWeight: FontWeight.w600),
      ),
    );
  }
}
