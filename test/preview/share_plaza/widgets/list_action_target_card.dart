/// 举报 / 整改页顶部的清单摘要卡（只展示对象，不承载操作）。
library;

import 'package:flutter/material.dart';

import '../models.dart';
import '../tokens.dart';

class ListActionTargetCard extends StatelessWidget {
  const ListActionTargetCard({super.key, required this.list});

  final ShareList list;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey<String>('list-action-target-card'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: cs.outlineVariant.withValues(alpha: 0.8),
          width: 0.7,
        ),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: cs.secondaryContainer,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              Icons.menu_book_rounded,
              size: 20,
              color: cs.onSecondaryContainer,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  list.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.itemTitle(context).copyWith(fontSize: 14),
                ),
                const SizedBox(height: 2),
                Text(
                  '${list.author.nickname} · 共 ${list.totalCount} 条',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.meta(context).copyWith(fontSize: 11.5),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 举报 / 整改页共用的顶栏：返回 + 标题。
class ListActionTopBar extends StatelessWidget {
  const ListActionTopBar({
    super.key,
    required this.title,
    required this.onBack,
    required this.backKey,
  });

  final String title;
  final VoidCallback onBack;
  final Key backKey;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: SizedBox(
        height: 48,
        child: Row(
          children: <Widget>[
            IconButton(
              key: backKey,
              onPressed: onBack,
              tooltip: '返回',
              icon: Icon(Icons.arrow_back_rounded, color: cs.onSurface),
            ),
            const SizedBox(width: 2),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PlazaType.pageTitle(context).copyWith(fontSize: 18),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 底部固定提交栏：大号主按钮，键盘弹出时随 Scaffold 调整安全区。
class ListActionSubmitBar extends StatelessWidget {
  const ListActionSubmitBar({
    super.key,
    required this.label,
    required this.onPressed,
    required this.buttonKey,
  });

  final String label;
  final VoidCallback onPressed;
  final Key buttonKey;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(
          top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.7)),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      child: SafeArea(
        top: false,
        child: FilledButton(
          key: buttonKey,
          onPressed: onPressed,
          style: FilledButton.styleFrom(
            minimumSize: const Size.fromHeight(48),
            backgroundColor: cs.primary,
            foregroundColor: cs.onPrimary,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
            textStyle: PlazaType.action(context, color: cs.onPrimary),
          ),
          child: Text(label),
        ),
      ),
    );
  }
}
