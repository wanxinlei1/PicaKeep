import 'package:flutter/material.dart';
import 'package:picakeep/foundation/ai/ai_result_cover.dart';
import 'package:picakeep/foundation/ai/ai_result_item.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';

import 'work_cover.dart';
import 'work_cover_image.dart';

/// 聊天横卡、全屏清单与待下载清单共用封面和资料失效规则。
class AiResultCoverBuilder extends StatelessWidget {
  const AiResultCoverBuilder({
    super.key,
    required this.item,
    required this.builder,
    this.headersBuilder,
    this.requestCategory = CoverOwnerKind.aiConversation,
  });

  final AiResultItem item;
  final Widget Function(BuildContext, ImageProvider<Object>?) builder;

  /// 只在网络兜底时读取；账号变化由公共封面组件的来源代际触发重查。
  final Map<String, String> Function()? headersBuilder;
  final CoverOwnerKind requestCategory;

  @override
  Widget build(BuildContext context) {
    return WorkCoverBuilder(
      identity: (item.source, item.id, item.coverUrl),
      resolve: () => resolveAiResultCover(item,
          headersBuilder: headersBuilder, requestCategory: requestCategory),
      builder: builder,
    );
  }
}

/// 小封面按实际显示尺寸解码；空地址仍先查本地，而不是提前显示永久占位。
class AiResultCover extends StatelessWidget {
  const AiResultCover({
    super.key,
    required this.item,
    required this.width,
    required this.height,
    this.headersBuilder,
    this.requestCategory = CoverOwnerKind.aiConversation,
  });

  final AiResultItem item;
  final double width;
  final double height;
  final Map<String, String> Function()? headersBuilder;
  final CoverOwnerKind requestCategory;

  @override
  Widget build(BuildContext context) => AiResultCoverBuilder(
        item: item,
        headersBuilder: headersBuilder,
        requestCategory: requestCategory,
        builder: (context, provider) {
          final placeholder = SizedBox(
            width: width,
            height: height,
            child: const Icon(Icons.image_not_supported_outlined),
          );
          if (provider == null) return placeholder;
          return WorkCoverImage(
            provider: provider,
            width: width,
            height: height,
            placeholderBuilder: (_) => placeholder,
          );
        },
      );
}
