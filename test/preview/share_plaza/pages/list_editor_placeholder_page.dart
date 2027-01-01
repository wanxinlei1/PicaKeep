/// 清单编辑器占位页（主稿预留入口，真实编辑器由后续代理接入）。
///
/// ⚠️ 编辑器接入点：见 `editor_entry.dart` 的 [SharePlazaEditorEntry.editRoute] /
/// [SharePlazaEditorEntry.createRoute]。把返回的真实编辑页替换进去即可；
/// 当前这个占位页只负责把入口的视觉、标题、返回与「即将开放」说清楚。
library;

import 'package:flutter/material.dart';

import '../models.dart';
import '../tokens.dart';
import '../widgets/cover_art.dart';
import '../widgets/plaza_state_views.dart';

class ListEditorPlaceholderPage extends StatelessWidget {
  const ListEditorPlaceholderPage.edit({
    super.key,
    required ShareList list,
    required ShareShelf shelf,
  })  : _list = list,
        _shelf = shelf,
        _isCreate = false;

  const ListEditorPlaceholderPage.create({
    super.key,
    required ShareShelf shelf,
  })  : _list = null,
        _shelf = shelf,
        _isCreate = true;

  final ShareList? _list;
  final ShareShelf _shelf;
  final bool _isCreate;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String pageTitle = _isCreate ? '新建清单' : '编辑清单';
    return Scaffold(
      backgroundColor: cs.surface,
      body: SafeArea(
        bottom: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
            child: Column(
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: SizedBox(
                    height: 48,
                    child: Row(
                      children: <Widget>[
                        IconButton(
                          onPressed: () => Navigator.of(context).maybePop(),
                          tooltip: '返回',
                          icon: Icon(Icons.arrow_back_rounded, color: cs.onSurface),
                        ),
                        const SizedBox(width: 2),
                        Expanded(
                          child: Text(
                            pageTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: PlazaType.pageTitle(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: LayoutBuilder(
                    builder: (BuildContext context, BoxConstraints constraints) {
                      const EdgeInsets padding = EdgeInsets.fromLTRB(24, 4, 24, 24);
                      final double minHeight = (constraints.maxHeight - padding.vertical)
                          .clamp(0.0, double.infinity);
                      return SingleChildScrollView(
                        padding: padding,
                        child: ConstrainedBox(
                          constraints: BoxConstraints(minHeight: minHeight),
                          child: Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 320),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.center,
                                children: <Widget>[
                                  const PaperStatusIllustration(
                                    kind: PaperArtKind.editor,
                                  ),
                                  const SizedBox(height: PlazaSpace.xl),
                                  Text(
                                    _isCreate ? '新的清单，从这里开始' : '编辑器正在赶来',
                                    textAlign: TextAlign.center,
                                    style: PlazaType.screenTitle(context),
                                  ),
                                  const SizedBox(height: PlazaSpace.sm),
                                  Text(
                                    _isCreate
                                        ? '之后可以在这里给清单起个名字、写一句简介，再一条条挑选要分享的内容。'
                                        : '之后可以在这里整理标题、简介、标签与条目。先回去继续翻翻清单。',
                                    textAlign: TextAlign.center,
                                    style: PlazaType.body(
                                      context,
                                      color: cs.onSurfaceVariant,
                                    ),
                                  ),
                                  const SizedBox(height: PlazaSpace.xl),
                                  if (_list != null)
                                    _DraftSummary(list: _list, shelf: _shelf)
                                  else
                                    _CreateHint(shelf: _shelf),
                                  const SizedBox(height: PlazaSpace.xl),
                                  SizedBox(
                                    width: double.infinity,
                                    child: FilledButton(
                                      onPressed: () =>
                                          Navigator.of(context).maybePop(),
                                      child: Text(
                                        _isCreate ? '回到广场' : '回到清单',
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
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

/// 编辑模式下展示要整理的清单摘要（不含任何隐藏条数）。
class _DraftSummary extends StatelessWidget {
  const _DraftSummary({required this.list, required this.shelf});

  final ShareList list;
  final ShareShelf shelf;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final List<ShareItem> visible = list.visibleItems(shelf);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(PlazaSpace.md),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Row(
        children: <Widget>[
          CoverDeck(items: visible, width: 54),
          const SizedBox(width: PlazaSpace.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '正在整理的清单',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.eyebrow(
                    context,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  list.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.itemTitle(context).copyWith(fontSize: 14.5),
                ),
                const SizedBox(height: 4),
                Text(
                  '${visible.length} 条 · ${shelf.label}档',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.meta(context),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CreateHint extends StatelessWidget {
  const _CreateHint({required this.shelf});

  final ShareShelf shelf;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(PlazaSpace.md),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.edit_note_rounded, size: 24, color: cs.primary),
          const SizedBox(width: PlazaSpace.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '起步很简单',
                  style: PlazaType.itemTitle(context).copyWith(fontSize: 14),
                ),
                const SizedBox(height: 2),
                Text(
                  '先定一个标题，再慢慢补条目 · 默认 ${shelf.label}档',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.meta(context),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
