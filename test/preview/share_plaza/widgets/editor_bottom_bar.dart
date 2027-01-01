/// 分享清单编辑/草稿页 · 底部固定操作栏。
///
/// 一行轻状态（未保存修改 / 已保存到本机 · HH:mm / 已发布 + 今日剩余额度）+
/// 两个 52 高的按钮：「保存草稿」（次，只写本地态）与主按钮（预览并发布 /
/// 预览并更新 / 完成并返回）。底栏贴底 + 顶部 0.6px 细线，与主稿底栏同一口径；
/// 内容居中、最宽 480，宽画幅不横向拉满。所有可点区 ≥48。
library;

import 'package:flutter/material.dart';

import '../tokens.dart';

class EditorBottomBar extends StatelessWidget {
  const EditorBottomBar({
    super.key,
    required this.statusText,
    required this.statusIcon,
    required this.statusHighlight,
    required this.primaryLabel,
    required this.primaryIcon,
    required this.onPrimary,
    required this.onSaveDraft,
  });

  final String statusText;
  final IconData statusIcon;

  /// 已发布状态用主色强调；其余用次要字色，保持安静。
  final bool statusHighlight;

  final String primaryLabel;
  final IconData primaryIcon;
  final VoidCallback onPrimary;
  final VoidCallback onSaveDraft;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Color statusColor =
        statusHighlight ? cs.primary : cs.onSurfaceVariant;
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
          // heightFactor: 1 —— bottomNavigationBar 收到松约束，Center 只包住
          // 底栏自身高度，避免把页面 body 挤成 0 高（同 PlazaBottomBar）。
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Padding(
                          padding: const EdgeInsets.only(top: 1),
                          child: Icon(
                            statusIcon,
                            size: 14,
                            color: statusColor,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            statusText,
                            key: const ValueKey<String>('editor-status-line'),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: PlazaType.meta(
                              context,
                              color: statusColor,
                              fontWeight: FontWeight.w600,
                            ).copyWith(fontSize: 11.5, height: 1.4),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: <Widget>[
                        OutlinedButton(
                          key: const ValueKey<String>('editor-save-bottom'),
                          onPressed: onSaveDraft,
                          style: OutlinedButton.styleFrom(
                            foregroundColor: cs.primary,
                            minimumSize: const Size(104, 52),
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius:
                                  BorderRadius.circular(PlazaRadius.field),
                            ),
                            side: BorderSide(color: cs.outlineVariant),
                            textStyle: PlazaType.action(
                              context,
                              color: cs.primary,
                            ).copyWith(fontSize: 13.5),
                          ),
                          child: const Text('保存草稿'),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: FilledButton.icon(
                            key: const ValueKey<String>('editor-primary-button'),
                            onPressed: onPrimary,
                            icon: Icon(primaryIcon, size: 18),
                            label: Text(
                              primaryLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            style: FilledButton.styleFrom(
                              minimumSize: const Size.fromHeight(52),
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 12),
                            ),
                          ),
                        ),
                      ],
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
