/// 「发布须知」底部面板（更多菜单 → 发布须知）。
///
/// 这是产品文案：解释两档可见范围、混合清单的筛选口径、发布前的小建议。
/// 不暴露工程类型编号，也不提预览控制。
library;

import 'package:flutter/material.dart';

import '../tokens.dart';

Future<void> showPublishNotesSheet(BuildContext context) {
  final ColorScheme cs = Theme.of(context).colorScheme;
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: cs.surfaceContainerLow,
    barrierColor: cs.scrim.withValues(alpha: 0.40),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(PlazaRadius.sheet),
      ),
    ),
    clipBehavior: Clip.antiAlias,
    builder: (BuildContext context) => const _PublishNotesSheet(),
  );
}

class _PublishNotesSheet extends StatelessWidget {
  const _PublishNotesSheet();

  static const List<(String, String, String)> _notes = <(String, String, String)>[
    (
      '01',
      '两档可见范围',
      '广场分为「全年龄」与「R18」两档。全年龄档只展示全年龄清单，以及混合清单里的安全条目；仅 R18 的清单不会出现在全年龄档。',
    ),
    (
      '02',
      '混合清单怎么算',
      '发布时选择「部分可见」：标记为成人向的条目只在 R18 档出现。全年龄档只显示其余条目与对应条数，不展示被隐藏条目的封面，也不提示被隐藏的数量。',
    ),
    (
      '03',
      '发布前的小检查',
      '写一句能让陌生人知道「这份清单适合谁」的简介，再给每条挑两三个贴切的标签。剩下的，就交给来逛的人慢慢翻。',
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 10, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: cs.outlineVariant,
                  borderRadius: BorderRadius.circular(PlazaRadius.pill),
                ),
              ),
            ),
            const SizedBox(height: PlazaSpace.sm),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '发布须知',
                    style: PlazaType.screenTitle(context),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.of(context).maybePop(),
                  tooltip: '关闭发布须知',
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(right: PlazaSpace.xxl),
              child: Text(
                '在广场分享清单前，先了解两档的展示规则。',
                style: PlazaType.bodySmall(context),
              ),
            ),
            const SizedBox(height: PlazaSpace.lg),
            for (int index = 0; index < _notes.length; index++) ...<Widget>[
              if (index > 0) const SizedBox(height: PlazaSpace.md),
              _NoteRow(
                index: _notes[index].$1,
                title: _notes[index].$2,
                body: _notes[index].$3,
              ),
            ],
            const SizedBox(height: PlazaSpace.lg),
            Container(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
              decoration: BoxDecoration(
                color: cs.surfaceContainer,
                borderRadius: BorderRadius.circular(PlazaRadius.field),
                border: Border.all(
                  color: cs.outlineVariant.withValues(alpha: 0.85),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(
                      Icons.lock_outline_rounded,
                      size: 16,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'R18 内容仅限成年人阅读，请勿向未成年人分享。',
                      style: PlazaType.bodySmall(context)
                          .copyWith(fontSize: 12, height: 1.5),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: PlazaSpace.lg),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: () => Navigator.of(context).maybePop(),
                child: const Text('知道了'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _NoteRow extends StatelessWidget {
  const _NoteRow({
    required this.index,
    required this.title,
    required this.body,
  });

  final String index;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SizedBox(
          width: 26,
          child: Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              index,
              style: PlazaType.meta(
                context,
                color: cs.primary,
                fontWeight: FontWeight.w700,
              ).copyWith(fontSize: 11, letterSpacing: 0.5),
            ),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                title,
                style: PlazaType.itemTitle(context).copyWith(fontSize: 14.5),
              ),
              const SizedBox(height: PlazaSpace.xs),
              Text(
                body,
                style: PlazaType.bodySmall(context).copyWith(
                  fontSize: 12.5,
                  height: 1.58,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
