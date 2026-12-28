import 'package:flutter/material.dart';
import 'package:picakeep/components/tag_actions.dart';
import 'package:picakeep/network/base_comic.dart';

enum _OnlineComicContextAction { batchDownload, block }

Future<void> showOnlineComicContextMenu({
  required BuildContext context,
  required BaseComic comic,
  required Offset globalPosition,
  VoidCallback? onBatchDownload,
}) async {
  if (onBatchDownload == null) {
    await showComicBlocking(context, comic);
    return;
  }

  final overlay = Overlay.of(context).context.findRenderObject();
  if (overlay is! RenderBox) return;
  final position = overlay.globalToLocal(globalPosition);
  final action = await showMenu<_OnlineComicContextAction>(
    context: context,
    position: RelativeRect.fromLTRB(
      position.dx,
      position.dy,
      overlay.size.width - position.dx,
      overlay.size.height - position.dy,
    ),
    items: const [
      PopupMenuItem(
        value: _OnlineComicContextAction.batchDownload,
        child: ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.download_outlined),
          title: Text('多选下载'),
        ),
      ),
      PopupMenuItem(
        value: _OnlineComicContextAction.block,
        child: ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.block_outlined),
          title: Text('屏蔽作品关键词'),
        ),
      ),
    ],
  );
  if (!context.mounted) return;

  switch (action) {
    case _OnlineComicContextAction.batchDownload:
      onBatchDownload();
      break;
    case _OnlineComicContextAction.block:
      await showComicBlocking(context, comic);
      break;
    case null:
      break;
  }
}
