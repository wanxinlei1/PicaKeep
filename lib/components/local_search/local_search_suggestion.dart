import 'package:flutter/material.dart';

import 'package:picakeep/tools/tags_translation.dart';

/// 一条本地搜索建议（标签或作者）。
///
/// 展示所需的数据都在这里：
/// - [value]：标题（标签为 `namespace:value` 里的值，作者条目保留 `作者: ` 前缀，
///   与建议数据源 `collectChips` 的字符串格式一致）；
/// - [cn]：中文译文，仅在标签条目且译文与 [value] 不同时展示；
/// - [namespace]：标签分类（如 `parody`），作者条目固定为 `作者`。
///
/// 展示与点击解耦：页面按自己的设置决定点击后填入 [value] 还是 [cn]，
/// 组件不持有 `settings` / `appdata` 依赖。
@immutable
class LocalSearchSuggestion {
  const LocalSearchSuggestion({
    required this.namespace,
    required this.value,
    this.cn = '',
    this.isAuthor = false,
  });

  /// 标签分类；作者条目为 `作者`。
  final String namespace;

  /// 展示值。作者条目形如 `作者: 少女映画`，其余为 `namespace:value` 里的值。
  final String value;

  /// 中文译文；无译文时为空串。
  final String cn;

  /// 是否为作者建议（标题保留 `作者: ` 前缀，副标题显示「作者」）。
  final bool isAuthor;

  /// 作者条目点击时使用的裸名字（剥掉 `作者: ` 前缀）；非作者条目原样返回。
  String get authorName => isAuthor && value.startsWith('作者: ')
      ? value.substring('作者: '.length).trim()
      : value;

  /// 标签条目点击时优先使用的译文（无译文或译文与原文相同时回退 [value]）。
  String get preferredText => cn.isNotEmpty && cn != value ? cn : value;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LocalSearchSuggestion &&
          namespace == other.namespace &&
          value == other.value &&
          cn == other.cn &&
          isAuthor == other.isAuthor;

  @override
  int get hashCode => Object.hash(namespace, value, cn, isAuthor);
}

/// 本地搜索建议列表（`LocalSearchPage` 与已下载页共用）。
///
/// 结构：标题「建议」+ 关闭按钮 + Divider + 可滚动列表；每个标签条目为
/// 「值 + 译文」一行（空间不足时自动换行到两行）+ `namespace · 分类` 单独一行，
/// 作者条目为两行「作者: 名字 / 作者」。
///
/// [maxHeight] 用于浮层下拉（建议列表自身收缩到内容高度，最多 maxHeight）；
/// 不传时要求父级提供有限高度（如放在 `Expanded` 里），列表会占满可用空间。
class LocalSearchSuggestionList extends StatelessWidget {
  const LocalSearchSuggestionList({
    super.key,
    required this.items,
    required this.onTap,
    this.onClose,
    this.maxHeight,
    this.title = '建议',
  });

  final List<LocalSearchSuggestion> items;
  final ValueChanged<LocalSearchSuggestion> onTap;

  /// 点关闭按钮时回调；为 null 时不显示关闭按钮。
  final VoidCallback? onClose;

  /// 列表最大高度；传值时按内容收缩，不传时占满父级剩余高度。
  final double? maxHeight;

  /// 顶部标题文案。
  final String title;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) {
      return const SizedBox.shrink();
    }
    final colorScheme = Theme.of(context).colorScheme;
    final list = ListView.builder(
      // 浮层模式必须 shrinkWrap（内容少时不要撑满 maxHeight）；
      // 占满模式交给 Expanded 提供约束，shrinkWrap 反而会多一次布局。
      shrinkWrap: maxHeight != null,
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        return ListTile(
          key: ValueKey<String>(
            'local-search-suggestion-${item.namespace}:${item.value}',
          ),
          dense: true,
          // 标签条目：值 + 译文自适应并排（宽够同一行、不够自动换行），
          // `namespace · 分类` 始终单独一行；作者条目保持原两行结构。
          title: item.isAuthor
              ? Text(item.value)
              : Wrap(
                  spacing: 8,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(item.value),
                    if (item.cn.isNotEmpty && item.cn != item.value)
                      Text(
                        item.cn,
                        style: TextStyle(
                          fontSize: 12,
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
          subtitle: item.isAuthor
              ? Text(
                  '作者',
                  style: TextStyle(
                    fontSize: 12,
                    color: colorScheme.onSurfaceVariant,
                  ),
                )
              : Text(
                  '${item.namespace} · ${tagTranslateCategory(item.namespace)}',
                  style: TextStyle(
                    fontSize: 11,
                    color: colorScheme.outline.withValues(alpha: 0.7),
                  ),
                ),
          onTap: () => onTap(item),
        );
      },
    );
    return Column(
      mainAxisSize: maxHeight == null ? MainAxisSize.max : MainAxisSize.min,
      children: [
        SizedBox(
          height: 48,
          child: Row(
            children: [
              const SizedBox(width: 20),
              Text(
                title,
                style: Theme.of(context)
                    .textTheme
                    .labelLarge
                    ?.copyWith(color: colorScheme.onSurfaceVariant),
              ),
              const Spacer(),
              if (onClose != null)
                IconButton(
                  icon: const Icon(Icons.close, size: 18),
                  tooltip: '关闭建议',
                  onPressed: onClose,
                ),
              const SizedBox(width: 8),
            ],
          ),
        ),
        const Divider(height: 1),
        if (maxHeight == null)
          Expanded(child: list)
        else
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight!),
            child: list,
          ),
      ],
    );
  }
}
