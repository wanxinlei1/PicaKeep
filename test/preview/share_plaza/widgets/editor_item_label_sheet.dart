/// 条目自定义标签添加 sheet。
///
/// 输入框输入时给「词表 + 标签库」推荐（与清单标签面板同源的建议表），点
/// 推荐直接添加；也允许输入任意词后点「添加」——推荐只是建议，不限制自定
/// tag。校验沿用 [editorLabelError]：非空、≤24 字、不重复、合计 ≤3 个。
library;

import 'package:flutter/material.dart';

import '../plaza_discovery.dart';
import '../plaza_tag_suggestions.dart';
import '../tokens.dart';
import 'editor_models.dart';
import 'editor_style.dart';

/// 打开「添加自定义标签」sheet。返回选中的标签；关闭 / 取消返回 null。
Future<String?> showEditorItemLabelSheet(
  BuildContext context, {
  required List<String> existing,
}) {
  final ColorScheme cs = Theme.of(context).colorScheme;
  return showModalBottomSheet<String>(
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
    builder: (BuildContext context) => EditorItemLabelSheet(existing: existing),
  );
}

class _LabelSuggestion {
  const _LabelSuggestion(this.name, this.detail);

  final String name;
  final String detail;
}

class EditorItemLabelSheet extends StatefulWidget {
  const EditorItemLabelSheet({super.key, required this.existing});

  final List<String> existing;

  @override
  State<EditorItemLabelSheet> createState() => _EditorItemLabelSheetState();
}

class _EditorItemLabelSheetState extends State<EditorItemLabelSheet> {
  final TextEditingController _controller = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String get _query => _controller.text.trim();

  List<_LabelSuggestion> _suggestions() {
    final String query = _query.toLowerCase();
    final Set<String> taken = <String>{...widget.existing};
    final List<_LabelSuggestion> out = <_LabelSuggestion>[];
    void addVocabulary(PlazaTag tag) {
      if (!taken.add(tag.name)) return;
      out.add(_LabelSuggestion(tag.name, '词表 · ${tag.group.label}'));
    }

    if (query.isEmpty) {
      // 输入为空时给一小份适合条目标签的默认推荐；不是限制，只是起点。
      const List<String> defaults = <String>[
        '慢阅读',
        '治愈',
        '深夜',
        '旧书摊',
        '雨天',
        '短篇集',
      ];
      for (final String name in defaults) {
        for (final PlazaTag tag in kPlazaTagVocabulary) {
          if (tag.name == name) {
            addVocabulary(tag);
            break;
          }
        }
      }
    } else {
      for (final PlazaTag tag in kPlazaTagVocabulary) {
        if (tag.name.toLowerCase().contains(query)) addVocabulary(tag);
      }
      for (final PlazaTagSuggestion suggestion
          in searchPlazaTagSuggestions(_query)) {
        if (!taken.add(suggestion.name)) continue;
        out.add(
          _LabelSuggestion(
            suggestion.name,
            '标签库 · ${plazaTagNamespaceLabel(suggestion.namespace)}',
          ),
        );
      }
    }
    return out.take(8).toList(growable: false);
  }

  void _pick(String raw) {
    final String? error = editorLabelError(
      raw: raw,
      existing: widget.existing,
    );
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.of(context).pop(raw.trim());
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final List<_LabelSuggestion> suggestions = _suggestions();
    final String query = _query;

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
            child: SingleChildScrollView(
              key: const ValueKey<String>('editor-label-sheet'),
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 18),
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
                  const SizedBox(height: 4),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '添加自定义标签',
                          style: PlazaType.itemTitle(context).copyWith(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      IconButton(
                        key: const ValueKey<String>(
                          'editor-label-sheet-close',
                        ),
                        tooltip: '关闭',
                        onPressed: () => Navigator.of(context).pop(),
                        icon: Icon(
                          Icons.close_rounded,
                          size: 20,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  Text(
                    '${widget.existing.length} / $editorMaxLabelsPerItem 已用 · '
                    '推荐只是建议，也可以直接写自己的词。',
                    style: PlazaType.meta(context).copyWith(fontSize: 11.5),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          key: const ValueKey<String>(
                            'editor-label-sheet-field',
                          ),
                          controller: _controller,
                          autofocus: true,
                          textInputAction: TextInputAction.done,
                          onChanged: (_) => setState(() => _error = null),
                          onSubmitted: (_) => _pick(_controller.text),
                          style: PlazaType.body(context).copyWith(
                            fontSize: 14,
                          ),
                          decoration: editorInputDecoration(
                            context,
                            hintText: '输入标签，可搜索推荐',
                            counterText: '',
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        height: 48,
                        child: FilledButton(
                          key: const ValueKey<String>(
                            'editor-label-sheet-submit',
                          ),
                          onPressed: () => _pick(_controller.text),
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(64, 48),
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                          ),
                          child: const Text(
                            '添加',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 5, left: 2),
                      child: Text(
                        _error!,
                        style: PlazaType.meta(context).copyWith(
                          fontSize: 12,
                          color: cs.error,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  const SizedBox(height: 14),
                  Row(
                    children: <Widget>[
                      Text('推荐', style: _miniTitle(context)),
                      if (query.isNotEmpty) ...<Widget>[
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '匹配「$query」',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: PlazaType.meta(context).copyWith(
                              fontSize: 11,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  if (suggestions.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        query.isEmpty
                            ? '暂时没有推荐，直接输入并点「添加」也可以。'
                            : '没有匹配的推荐——直接点「添加」，支持任意自定义标签。',
                        style: PlazaType.meta(context).copyWith(
                          fontSize: 11.5,
                          height: 1.5,
                        ),
                      ),
                    )
                  else
                    for (final _LabelSuggestion suggestion in suggestions)
                      _LabelSuggestionRow(
                        suggestion: suggestion,
                        onTap: () => _pick(suggestion.name),
                      ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

TextStyle _miniTitle(BuildContext context) => PlazaType.meta(
      context,
      color: Theme.of(context).colorScheme.onSurface,
      fontWeight: FontWeight.w600,
    ).copyWith(fontSize: 12, height: 1.3);

class _LabelSuggestionRow extends StatelessWidget {
  const _LabelSuggestionRow({required this.suggestion, required this.onTap});

  final _LabelSuggestion suggestion;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return InkWell(
      key: ValueKey<String>(
        'editor-label-sheet-suggestion-${suggestion.name}',
      ),
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
          child: Row(
            children: <Widget>[
              Icon(
                Icons.sell_outlined,
                size: 14,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '#${suggestion.name}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.tag(context).copyWith(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  suggestion.detail,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: PlazaType.meta(context).copyWith(fontSize: 11),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '添加',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: cs.primary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
