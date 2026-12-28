import 'package:flutter/material.dart';

import 'package:picakeep/foundation/local_favorites_sort.dart';
import 'package:picakeep/tools/translations.dart';

/// 本地收藏排序选项的底部单选表（124 §124.1）。
///
/// 为什么是底部表而不是下拉菜单：7 个选项带方向文案，底部表的行高 ≥ 56、可读性
/// 和点击区都更好，也与项目其它单选面板的形态一致。选中项用勾标出；点一项即
/// 返回并立即生效（持久化与刷新由调用方负责）。
///
/// 菜单项固定为 [LocalFavoritesSort.values]（7 项，不增删）：默认 / 名称 ↑ / 名称 ↓
/// / 加入时间 新→旧 / 加入时间 旧→新 / 已下载优先 / 未下载优先。
Future<LocalFavoritesSort?> showLocalFavoritesSortSheet(
  BuildContext context, {
  required LocalFavoritesSort current,
}) {
  return showModalBottomSheet<LocalFavoritesSort>(
    context: context,
    showDragHandle: true,
    // 7 项 + 标题在矮屏/大字号下会超过默认的 9/16 高度限制：允许更高并包一层
    // 可滚动容器，保证「未下载优先」等末尾项始终可达（不会溢出/点不到）。
    isScrollControlled: true,
    builder: (sheetContext) {
      final theme = Theme.of(sheetContext);
      return SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.8,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                  child: Text(
                    '排序'.tl,
                    style: theme.textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                for (final sort in LocalFavoritesSort.values)
                  ListTile(
                    key: ValueKey<String>('local-favorites-sort-${sort.name}'),
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 24),
                    title: Text(localFavoritesSortLabel(sort).tl),
                    selected: sort == current,
                    trailing: sort == current
                        ? Icon(Icons.check, color: theme.colorScheme.primary)
                        : null,
                    onTap: () => Navigator.of(sheetContext).pop(sort),
                  ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      );
    },
  );
}
