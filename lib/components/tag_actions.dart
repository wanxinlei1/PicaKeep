import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:picakeep/foundation/query_collections.dart';
import 'operation_feedback.dart';
import 'package:picakeep/network/base_comic.dart';

class TagActionData {
  const TagActionData(
      {required this.sourceKey,
      required this.rawTag,
      required this.rawQuery,
      required this.displayText,
      this.rawNamespace = ''});
  final String sourceKey, rawTag, rawQuery, displayText, rawNamespace;
  FavoriteQueryMetadata get favoriteMetadata => FavoriteQueryMetadata(
      kind:
          const {'作者', 'author', 'artist'}.contains(rawNamespace.toLowerCase())
              ? FavoriteQueryKind.author
              : FavoriteQueryKind.tag,
      content: rawTag,
      namespace: rawNamespace);
  bool get valid =>
      rawTag.trim().isNotEmpty &&
      rawQuery.trim().isNotEmpty &&
      !{'未知', 'unknown', 'n/a', '--', '-'}
          .contains(rawTag.trim().toLowerCase());
  static TagActionData forSource(
      String source, String raw, String namespace, String display) {
    var value = raw;
    var ns = namespace;
    if (source == 'ehentai' && raw.contains(':')) {
      final i = raw.indexOf(':');
      ns = raw.substring(0, i);
      value = raw.substring(i + 1);
    }
    final query = source == 'ehentai' && ns.isNotEmpty && !value.contains('"')
        ? '$ns:"$value\$"'
        : raw;
    return TagActionData(
        sourceKey: source,
        rawTag: value,
        rawNamespace: ns,
        rawQuery: query,
        displayText: display);
  }
}

Future<void> showTagActions(BuildContext context, TagActionData data) async {
  if (!data.valid) return;
  final choice = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      builder: (c) => SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
            ListTile(
                title: Text(data.displayText), subtitle: Text(data.rawTag)),
            ListTile(
                leading: const Icon(Icons.copy),
                title: const Text('复制原文'),
                onTap: () => Navigator.pop(c, 'copy')),
            ListTile(
                leading: const Icon(Icons.block),
                title: const Text('全局屏蔽'),
                subtitle: const Text('按关键词匹配已取得的标题、描述及标签，不删除资料'),
                onTap: () => Navigator.pop(c, 'block')),
            ListTile(
                leading: const Icon(Icons.bookmark_add_outlined),
                title: const Text('收藏此标签查询'),
                onTap: () => Navigator.pop(c, 'favorite'))
          ])));
  if (choice == null || !context.mounted) return;
  try {
    var changed = true;
    if (choice == 'copy') {
      await Clipboard.setData(ClipboardData(text: data.rawTag));
    } else if (choice == 'block') {
      changed = await QueryCollections.addBlocking(data.rawTag);
    } else {
      changed = await QueryCollections.addFavorite(
          data.sourceKey, data.rawQuery,
          metadata: data.favoriteMetadata);
    }
    if (context.mounted) {
      showOperationFeedback(
          context,
          choice == 'copy'
              ? '已复制原文'
              : changed
                  ? (choice == 'block' ? '已加入全局屏蔽' : '已收藏标签查询')
                  : '已存在',
          kind: OperationFeedbackKind.tag,
          status: changed
              ? OperationFeedbackStatus.success
              : OperationFeedbackStatus.existing);
    }
  } catch (_) {
    if (context.mounted) {
      showOperationFeedback(context, '保存失败，请重试',
          kind: OperationFeedbackKind.tag,
          status: OperationFeedbackStatus.failed);
    }
  }
}

class TagAction extends StatelessWidget {
  const TagAction(
      {super.key, required this.data, required this.child, this.onTap});
  final TagActionData data;
  final Widget child;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) => GestureDetector(
      onSecondaryTap: () => unawaited(showTagActions(context, data)),
      child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.f10, shift: true): () =>
                unawaited(showTagActions(context, data)),
            const SingleActivator(LogicalKeyboardKey.contextMenu): () =>
                unawaited(showTagActions(context, data)),
          },
          child: Focus(
              child: Semantics(
                  button: true,
                  label: '${data.displayText}，点击搜索，长按更多操作',
                  onLongPress: () => unawaited(showTagActions(context, data)),
                  child: InkWell(
                      onTap: onTap,
                      onLongPress: () =>
                          unawaited(showTagActions(context, data)),
                      child: child)))));
}

Future<void> showComicBlocking(BuildContext context, BaseComic comic) async {
  final candidates = <String>{comic.title, comic.subTitle, ...comic.tags}
      .where((v) => v.trim().isNotEmpty)
      .toList();
  final value = await showDialog<String>(
      context: context,
      builder: (_) => _ComicBlockingDialog(candidates: candidates));
  if (value == null) return;
  try {
    final changed = await QueryCollections.addBlocking(value);
    if (context.mounted) {
      showOperationFeedback(context, changed ? '已加入全局屏蔽' : '关键词已存在',
          kind: OperationFeedbackKind.tag,
          status: changed
              ? OperationFeedbackStatus.success
              : OperationFeedbackStatus.existing);
    }
  } catch (_) {
    if (context.mounted) {
      showOperationFeedback(context, '屏蔽保存失败',
          kind: OperationFeedbackKind.tag,
          status: OperationFeedbackStatus.failed);
    }
  }
}

class _ComicBlockingDialog extends StatefulWidget {
  const _ComicBlockingDialog({required this.candidates});
  final List<String> candidates;
  @override
  State<_ComicBlockingDialog> createState() => _ComicBlockingDialogState();
}

class _ComicBlockingDialogState extends State<_ComicBlockingDialog> {
  late final _controller = TextEditingController();
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
          title: const Text('全局关键词屏蔽'),
          content: SizedBox(
              width: 440,
              child: SingleChildScrollView(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Text('关键词作用于所有在线源已取得的标题、描述和标签；区分大小写。多个词用分号分隔。'),
                TextField(
                    controller: _controller,
                    decoration: const InputDecoration(labelText: '原始关键词')),
                Wrap(spacing: 6, runSpacing: 4, children: [
                  for (final raw in widget.candidates)
                    ActionChip(
                        label: Text(raw),
                        onPressed: () => setState(() => _controller.text = raw))
                ])
              ]))),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(context, _controller.text),
                child: const Text('屏蔽'))
          ]);
}
