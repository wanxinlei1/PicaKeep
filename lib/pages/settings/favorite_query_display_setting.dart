import 'package:flutter/material.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/foundation/favorite_query_display.dart';

class FavoriteQueryDisplayOrderTile extends StatelessWidget {
  const FavoriteQueryDisplayOrderTile({super.key});

  Future<void> _pick(BuildContext context) async {
    final current = FavoriteQueryDisplayOrder.fromSettings(appdata.settings);
    final selected = await showDialog<FavoriteQueryDisplayOrder>(
        context: context,
        builder: (context) => SimpleDialog(
              title: const Text('收藏标签和搜索词的字段顺序'),
              children: [
                const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 24, vertical: 8),
                    child: Text('只调整类型、内容、来源的显示顺序，不改变收藏列表顺序。')),
                for (final order in FavoriteQueryDisplayOrder.values)
                  SimpleDialogOption(
                      key: ValueKey('favorite-query-order-${order.value}'),
                      onPressed: () => Navigator.pop(context, order),
                      child: Row(children: [
                        Icon(order == current ? Icons.check : Icons.sort),
                        const SizedBox(width: 12),
                        Expanded(child: Text(order.label)),
                      ])),
              ],
            ));
    if (selected == null || selected == current || !context.mounted) return;
    try {
      await ComicSourcePreferences.save(
          {favoriteQueryDisplayOrderSettingIndex: selected.value});
    } catch (_) {
      if (context.mounted) {
        showOperationFeedback(context, '显示顺序保存失败，请重试',
            status: OperationFeedbackStatus.failed);
      }
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
      valueListenable: App.displaySettingsVersion,
      builder: (context, _, __) => ListTile(
            key: const ValueKey('favorite-query-display-order-setting'),
            title: const Text('收藏标签和搜索词的字段顺序'),
            subtitle: Text(
                FavoriteQueryDisplayOrder.fromSettings(appdata.settings).label),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _pick(context),
          ));
}
