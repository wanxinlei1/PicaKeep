/// 分享清单编辑/草稿页 · 返回时的「未保存修改」确认弹层。
///
/// 三个决定：保存草稿 / 放弃修改 / 取消。点遮罩、系统返回与右上角关闭都算
/// 「取消」（留在编辑器）；没有未保存修改时页面会直接返回，不经过这里，更
/// 不会静默保存。
library;

import 'package:flutter/material.dart';

import '../tokens.dart';

enum EditorLeaveDecision {
  /// 保存到本机后离开（不发布、不占发布额度）。
  saveDraft,

  /// 丢弃本次改动并离开。
  discard,

  /// 留在编辑器继续编辑。
  cancel,
}

Future<EditorLeaveDecision?> showEditorLeaveConfirmSheet(
  BuildContext context,
) {
  final ColorScheme cs = Theme.of(context).colorScheme;
  return showModalBottomSheet<EditorLeaveDecision>(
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
    builder: (BuildContext context) => const EditorLeaveConfirmSheet(),
  );
}

class EditorLeaveConfirmSheet extends StatelessWidget {
  const EditorLeaveConfirmSheet({super.key});

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return SafeArea(
      top: false,
      child: Center(
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
          child: SingleChildScrollView(
            key: const ValueKey<String>('editor-leave-sheet'),
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 12),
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
                const SizedBox(height: 10),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        '保存这次修改吗？',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: PlazaType.screenTitle(context),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey<String>('editor-leave-close'),
                      onPressed: () => Navigator.of(context).pop(
                        EditorLeaveDecision.cancel,
                      ),
                      tooltip: '取消并返回编辑',
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '这份清单还有未保存的修改。\n'
                  '保存后只留在本机，不会发布，也不占发布额度；放弃修改会丢掉这次改动。',
                  style: PlazaType.body(
                    context,
                    color: cs.onSurfaceVariant,
                  ).copyWith(fontSize: 13.5, height: 1.65),
                ),
                const SizedBox(height: 18),
                FilledButton(
                  key: const ValueKey<String>('editor-leave-save'),
                  onPressed: () =>
                      Navigator.of(context).pop(EditorLeaveDecision.saveDraft),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(52),
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                  ),
                  child: const Text('保存草稿'),
                ),
                const SizedBox(height: 10),
                OutlinedButton(
                  key: const ValueKey<String>('editor-leave-discard'),
                  onPressed: () =>
                      Navigator.of(context).pop(EditorLeaveDecision.discard),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size.fromHeight(52),
                    foregroundColor: cs.error,
                    side: BorderSide(
                      color: cs.error.withValues(alpha: 0.5),
                    ),
                    textStyle: PlazaType.action(
                      context,
                      color: cs.error,
                    ).copyWith(fontSize: 13.5),
                  ),
                  child: const Text('放弃修改'),
                ),
                const SizedBox(height: 2),
                TextButton(
                  key: const ValueKey<String>('editor-leave-cancel'),
                  onPressed: () =>
                      Navigator.of(context).pop(EditorLeaveDecision.cancel),
                  style: TextButton.styleFrom(
                    minimumSize: const Size.fromHeight(48),
                    foregroundColor: cs.onSurfaceVariant,
                    textStyle: PlazaType.action(
                      context,
                      color: cs.onSurfaceVariant,
                    ).copyWith(fontSize: 13.5),
                  ),
                  child: const Text('取消'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
