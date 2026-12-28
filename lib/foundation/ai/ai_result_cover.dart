import 'package:flutter/painting.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/network/base_comic.dart';

import '../cover_identity.dart';
import '../cover_lifecycle_store.dart';
import '../work_cover_resolver.dart';
import 'ai_result_item.dart';
import 'ai_sources.dart';

bool _isTrustedEhCover(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.userInfo.isNotEmpty ||
      (uri.hasPort && uri.port != 443) ||
      uri.hasFragment) {
    return false;
  }
  final host = uri.host.toLowerCase();
  return const ['ehgt.org', 'e-hentai.org', 'exhentai.org']
      .any((domain) => host == domain || host.endsWith('.$domain'));
}

/// 存档清单按来源与作品重新查找下载封面；缺地址也能复用当前本地文件。
/// AI 视觉附件有独立安全边界，仍由 ai_cover_loader.dart 处理。
Future<ImageProvider<Object>?> resolveAiResultCover(AiResultItem item,
    {Map<String, String> Function()? headersBuilder,
    CoverOwnerKind requestCategory = CoverOwnerKind.aiConversation}) {
  final identity = CoverIdentity.fromSource(item.source, item.id);
  return resolveWorkCover(
    identity: identity,
    candidates: [item.id],
    exactLocalId: item.id,
    fallbackCover: item.coverUrl,
    requestCategory: requestCategory,
    headersBuilder: (url) {
      // 存档/模型给出的 URL 不具有站点证明，不能把 EH Cookie 附到外站。
      if (normalizeAiSource(item.source) == aiSourceEhentai &&
          !_isTrustedEhCover(url)) {
        return null;
      }
      final source =
          identity == null ? null : ComicSource.find(identity.sourceKey);
      if (source != null && !source.isEnabled) return null;
      if (headersBuilder != null) {
        // 任务请求头在每次解析时读取，账号切换后不保留父级旧快照。
        // 同样受当前源可用性和上面的地址准入约束。
        return source?.isEnabled == true ? headersBuilder() : null;
      }
      return source?.imageHeadersBuilder?.call(CustomComic(item.title,
              item.author, url, item.id, item.tags, '', source.key)) ??
          const <String, String>{};
    },
  );
}
