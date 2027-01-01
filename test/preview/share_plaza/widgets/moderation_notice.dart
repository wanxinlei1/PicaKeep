/// 公开页面的管理状态红色提示（已下架清单 / 被封禁用户）。
///
/// 用于清单详情与用户页顶部，展示管理动作 + 管理员备注；颜色全部来自
/// ColorScheme 的 error 语义色（红色容器/红字），不写死 hex。
library;

import 'package:flutter/material.dart';

import '../tokens.dart';

class ModerationNoticeCard extends StatelessWidget {
  const ModerationNoticeCard({
    super.key,
    required this.title,
    this.subtitle = '',
    this.note = '',
    required this.icon,
  });

  final String title;
  final String subtitle;
  final String note;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String trimmedNote = note.trim();
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 13, 14, 13),
      decoration: BoxDecoration(
        color: cs.errorContainer,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.error.withValues(alpha: 0.45)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 20, color: cs.onErrorContainer),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  title,
                  style: PlazaType.itemTitle(context).copyWith(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: cs.onErrorContainer,
                  ),
                ),
                if (subtitle.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: PlazaType.bodySmall(
                      context,
                      color: cs.onErrorContainer,
                    ).copyWith(fontSize: 12.5, height: 1.5),
                  ),
                ],
                if (trimmedNote.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                    decoration: BoxDecoration(
                      color: cs.surface.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '管理员备注：$trimmedNote',
                      style: PlazaType.bodySmall(
                        context,
                        color: cs.onErrorContainer,
                      ).copyWith(fontSize: 12.5, height: 1.55),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
