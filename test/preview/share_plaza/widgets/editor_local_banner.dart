/// 分享清单编辑/草稿页 · 「本地优先」的两条轻横幅。
///
/// * [EditorLocalDraftBanner]：常驻在最上方，说明「本地草稿 · 保存在本机，
///   发布前不会上传」——信任感靠一句安静的事实，不靠大横幅说教；
/// * [EditorPublishedBanner]：发布成功后才出现，显示「已发布到广场」与一句
///   两档可见范围，让「本地草稿 → 已发布」的状态变化看得见。
library;

import 'package:flutter/material.dart';

import '../tokens.dart';

class EditorLocalDraftBanner extends StatelessWidget {
  const EditorLocalDraftBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey<String>('editor-local-banner'),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(PlazaRadius.field),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.85)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: cs.secondaryContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.smartphone_outlined,
              size: 16,
              color: cs.onSecondaryContainer,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text.rich(
                TextSpan(
                  children: <InlineSpan>[
                    TextSpan(
                      text: '本地草稿',
                      style: PlazaType.body(
                        context,
                        color: cs.onSurface,
                      ).copyWith(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        height: 1.5,
                      ),
                    ),
                    TextSpan(
                      text: ' · 保存在本机，发布前不会上传',
                      style: PlazaType.bodySmall(context).copyWith(
                        fontSize: 12.5,
                        height: 1.5,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class EditorPublishedBanner extends StatelessWidget {
  const EditorPublishedBanner({
    super.key,
    required this.updated,
    required this.line,
  });

  /// true 表示这是发布成功后的再次编辑更新，文案读作「已更新到广场」。
  final bool updated;

  /// 一句可见范围说明（例如「全年龄档可见 3 条 · 仅 R18 档 3 条」）。
  final String line;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Color foreground = cs.onPrimaryContainer;
    return Container(
      key: const ValueKey<String>('editor-published-banner'),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: cs.primaryContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.field),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              Icons.check_circle_outline_rounded,
              size: 18,
              color: foreground,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  updated ? '已更新到广场' : '已发布到广场',
                  key: const ValueKey<String>('editor-published-title'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.body(context, color: foreground).copyWith(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  line,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.bodySmall(
                    context,
                    color: foreground,
                  ).copyWith(fontSize: 12, height: 1.45),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
