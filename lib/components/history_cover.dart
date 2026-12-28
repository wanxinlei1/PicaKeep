import 'package:flutter/material.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/history_cover_resolver.dart';

import 'work_cover.dart';

/// 历史记录的封面适配；解析、资料失效和图片版本由共享入口处理。
class HistoryCoverBuilder extends StatelessWidget {
  const HistoryCoverBuilder({
    super.key,
    required this.item,
    required this.builder,
    this.resolve = resolveHistoryCover,
  });

  final History item;
  final Widget Function(BuildContext context, ImageProvider<Object>? provider)
      builder;
  final Future<ImageProvider<Object>?> Function(History item) resolve;

  @override
  Widget build(BuildContext context) => WorkCoverBuilder(
        // History 可变，保留字段快照才能发现同对象的封面地址更新。
        identity: (item.type.value, item.target, item.cover, resolve),
        resolve: () => resolve(item),
        builder: builder,
      );
}
