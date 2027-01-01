/// 侧栏两个入口的二级页：「我的收藏清单」与「最近看过」。
///
/// 侧栏不再内联铺开这些行，只保留两个入口；这里用广场同款 [ShareListCard]
/// 完整展示列表，点开进浏览详情。列表由广场页按当前档位/管理状态过滤后传入
/// 快照；空态给出对应提示。
library;

import 'package:flutter/material.dart';

import '../models.dart';
import '../tokens.dart';
import '../widgets/share_list_card.dart';

Route<void> buildPlazaCollectionRoute({
  required String title,
  required List<ShareList> lists,
  required ShareShelf shelf,
  required IconData emptyIcon,
  required String emptyText,
  required ValueChanged<ShareList> onOpenList,
}) =>
    MaterialPageRoute<void>(
      builder: (BuildContext context) => PlazaCollectionPage(
        title: title,
        lists: lists,
        shelf: shelf,
        emptyIcon: emptyIcon,
        emptyText: emptyText,
        onOpenList: onOpenList,
      ),
    );

class PlazaCollectionPage extends StatelessWidget {
  const PlazaCollectionPage({
    super.key,
    required this.title,
    required this.lists,
    required this.shelf,
    required this.emptyIcon,
    required this.emptyText,
    required this.onOpenList,
  });

  final String title;
  final List<ShareList> lists;
  final ShareShelf shelf;
  final IconData emptyIcon;
  final String emptyText;
  final ValueChanged<ShareList> onOpenList;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey<String>('plaza-collection-page'),
      backgroundColor: cs.surface,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
            child: Column(
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 16, 0),
                  child: SizedBox(
                    height: 48,
                    child: Row(
                      children: <Widget>[
                        IconButton(
                          key: const ValueKey<String>(
                            'plaza-collection-back',
                          ),
                          tooltip: '返回',
                          onPressed: () => Navigator.of(context).maybePop(),
                          icon: Icon(
                            Icons.arrow_back_rounded,
                            color: cs.onSurface,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            title,
                            key: const ValueKey<String>(
                              'plaza-collection-title',
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: PlazaType.pageTitle(context),
                          ),
                        ),
                        Text(
                          '${lists.length} 份',
                          style: PlazaType.meta(context).copyWith(fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                    children: <Widget>[
                      if (lists.isEmpty)
                        _CollectionEmpty(
                          icon: emptyIcon,
                          text: emptyText,
                        )
                      else
                        for (int i = 0; i < lists.length; i++) ...<Widget>[
                          if (i > 0) const SizedBox(height: 12),
                          ShareListCard(
                            key: ValueKey<String>(
                              'plaza-collection-item-${lists[i].id}',
                            ),
                            list: lists[i],
                            shelf: shelf,
                            onOpenDetail: () => onOpenList(lists[i]),
                          ),
                        ],
                    ],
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

class _CollectionEmpty extends StatelessWidget {
  const _CollectionEmpty({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey<String>('plaza-collection-empty'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(24, 32, 24, 32),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.card),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        children: <Widget>[
          Icon(icon, size: 30, color: cs.onSurfaceVariant),
          const SizedBox(height: 12),
          Text(
            text,
            textAlign: TextAlign.center,
            style: PlazaType.bodySmall(
              context,
              color: cs.onSurfaceVariant,
            ).copyWith(fontSize: 13, height: 1.6),
          ),
        ],
      ),
    );
  }
}
