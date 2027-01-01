/// 分享清单编辑/草稿页 · 共用的小样式与轻组件。
///
/// 只收拢「输入框装饰 / 区块小标题 / 必填与选填徽标 / 条目安全态 chip /
/// 就地错误行」这些在编辑区多处重复的样式，避免页面里散落裸 TextStyle 与
/// 字面色值。全部从 [ColorScheme] 与 [PlazaType] 派生，浅色 / 深色一致。
library;

import 'package:flutter/material.dart';

import '../tokens.dart';

/// 编辑区统一的输入框装饰：纸白底、12 圆角、细描边，聚焦时墨紫 1.6px。
///
/// 标题 / 简介 / 自定义标签 / 备注四处共用；[errorText] 原样交给
/// `InputDecoration`，保证「就地错误」与错误色边框同时出现。
InputDecoration editorInputDecoration(
  BuildContext context, {
  String? hintText,
  String? helperText,
  String? errorText,
  String? counterText,
}) {
  final ColorScheme cs = Theme.of(context).colorScheme;
  OutlineInputBorder border(Color color, double width) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(PlazaRadius.field),
        borderSide: BorderSide(color: color, width: width),
      );
  return InputDecoration(
    hintText: hintText,
    hintStyle: PlazaType.body(context, color: cs.onSurfaceVariant).copyWith(
      fontSize: 14,
      fontWeight: FontWeight.w400,
      height: 1.45,
    ),
    helperText: helperText,
    helperMaxLines: 2,
    helperStyle: PlazaType.meta(context).copyWith(fontSize: 11.5, height: 1.45),
    errorText: errorText,
    errorMaxLines: 2,
    errorStyle: PlazaType.meta(
      context,
      color: cs.error,
      fontWeight: FontWeight.w600,
    ).copyWith(fontSize: 12, height: 1.4),
    counterText: counterText,
    counterStyle: PlazaType.meta(context).copyWith(fontSize: 11),
    filled: true,
    fillColor: cs.surfaceContainerLowest,
    isDense: true,
    contentPadding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
    border: border(cs.outlineVariant, 1),
    enabledBorder: border(cs.outlineVariant, 1),
    focusedBorder: border(cs.primary, 1.6),
    disabledBorder: border(cs.outlineVariant.withValues(alpha: 0.5), 1),
    errorBorder: border(cs.error, 1.2),
    focusedErrorBorder: border(cs.error, 1.6),
  );
}

/// 区块小标题：与主稿详情页同一套「3px 墨紫竖条 + 16px 标题 + 右侧说明」。
class EditorSectionHeader extends StatelessWidget {
  const EditorSectionHeader({
    super.key,
    required this.title,
    this.trailing,
  });

  final String title;

  /// 右侧的一句轻说明（可为空，例如「共 3 条」）。
  final String? trailing;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Row(
      children: <Widget>[
        Container(
          width: 3,
          height: 15,
          decoration: BoxDecoration(
            color: cs.primary,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: PlazaType.sectionTitle(context),
          ),
        ),
        if (trailing != null) ...<Widget>[
          const SizedBox(width: 8),
          Text(
            trailing!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: PlazaType.meta(context).copyWith(fontSize: 12),
          ),
        ],
      ],
    );
  }
}

/// 「必填」小徽标（清单标题）。
class EditorRequiredBadge extends StatelessWidget {
  const EditorRequiredBadge({super.key});

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: cs.primaryContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.pill),
      ),
      child: Text(
        '必填',
        style: PlazaType.badge(
          context,
          color: cs.onPrimaryContainer,
        ).copyWith(fontSize: 10.5),
      ),
    );
  }
}

/// 「选填」小徽标（简介 / 备注）。
class EditorOptionalBadge extends StatelessWidget {
  const EditorOptionalBadge({super.key});

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(PlazaRadius.pill),
      ),
      child: Text(
        '选填',
        style: PlazaType.badge(
          context,
          color: cs.onSurfaceVariant,
        ).copyWith(fontSize: 10.5),
      ),
    );
  }
}

/// 条目安全状态 chip：全年龄 / 仅 R18。
///
/// 只表达作品本身的分级（来自收藏数据，不可在编辑器里改）；整份清单的公开
/// 范围由上方「内容分级」决定。配色与主稿档位徽标同一口径：安全用淡紫容器，
/// 仅 R18 用淡红容器 + 锁图标，不写死色值。
class EditorSafetyChip extends StatelessWidget {
  const EditorSafetyChip({super.key, required this.safe});

  final bool safe;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Color background = safe ? cs.secondaryContainer : cs.errorContainer;
    final Color foreground = safe ? cs.onSecondaryContainer : cs.onErrorContainer;
    final IconData icon = safe ? Icons.shield_outlined : Icons.lock_outline_rounded;
    final String label = safe ? '全年龄' : '仅 R18';
    return Semantics(
      label: '条目分级：$label',
      child: ExcludeSemantics(
        child: Container(
          height: 24,
          padding: const EdgeInsets.only(left: 7, right: 8),
          decoration: BoxDecoration(
            color: background,
            borderRadius: BorderRadius.circular(PlazaRadius.pill),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: 12, color: foreground),
              const SizedBox(width: 4),
              Text(
                label,
                maxLines: 1,
                style: PlazaType.badge(context, color: foreground),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 就地错误行（例如作品区缺作品）：小图标 + 错误色文案，嵌在对应区块里。
class EditorInlineError extends StatelessWidget {
  const EditorInlineError({
    super.key,
    required this.message,
  });

  final String message;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(Icons.error_outline_rounded, size: 15, color: cs.error),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            message,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: PlazaType.meta(
              context,
              color: cs.error,
              fontWeight: FontWeight.w600,
            ).copyWith(fontSize: 12, height: 1.45),
          ),
        ),
      ],
    );
  }
}

/// 只读小胶囊（用于展开卡片里的来源标签：类别 / 来源）。
class EditorMetaPill extends StatelessWidget {
  const EditorMetaPill({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(PlazaRadius.pill),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: PlazaType.tag(context, color: cs.onSurfaceVariant),
      ),
    );
  }
}
