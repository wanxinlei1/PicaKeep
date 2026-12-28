import 'dart:async';
import 'package:flutter/material.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:picakeep/pages/settings/settings_page.dart';

class BlockedComicPlaceholder extends StatelessWidget {
  const BlockedComicPlaceholder({super.key, this.height = 164});
  final double height;
  @override
  Widget build(BuildContext context) => SizedBox(
      height: height,
      child: Card(
          child: Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.visibility_off_outlined),
        const Text('已屏蔽'),
        TextButton(
            onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => const Dialog(
                    child: SizedBox(
                        width: 480,
                        height: 500,
                        child: KeywordBlockingSetting()))),
            child: const Text('管理屏蔽词'))
      ]))));
}

/// Chinese legacy blockers need the table before revealing content. Failure is
/// visible and retry reloads only the local translation asset, never comics.
class TagBlockingPendingPlaceholder extends StatefulWidget {
  const TagBlockingPendingPlaceholder({super.key, this.height = 164});
  final double height;
  @override
  State<TagBlockingPendingPlaceholder> createState() =>
      _TagBlockingPendingPlaceholderState();
}

class _TagBlockingPendingPlaceholderState
    extends State<TagBlockingPendingPlaceholder> {
  @override
  void initState() {
    super.initState();
    if (tagTranslationLoadState == TagTranslationLoadState.notLoaded) {
      scheduleMicrotask(_retry);
    }
  }

  void _retry() {
    if (mounted) unawaited(loadTagTranslations().catchError((_) {}));
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
      valueListenable: tagTranslationChanges,
      builder: (context, _, __) {
        final failed =
            tagTranslationLoadState == TagTranslationLoadState.failed;
        return SizedBox(
            height: widget.height,
            child: Card(
                child: Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(failed ? '标签屏蔽规则加载失败' : '正在准备标签屏蔽规则'),
              if (failed)
                TextButton.icon(
                    onPressed: _retry,
                    icon: const Icon(Icons.refresh),
                    label: const Text('重试规则'))
            ]))));
      });
}
