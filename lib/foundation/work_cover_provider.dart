import 'package:flutter/painting.dart';

import 'cover_identity.dart';
import 'cover_cache.dart';
import 'cover_lifecycle_store.dart';
import 'image_loader/stream_image_provider.dart';
import 'work_cover_resolver.dart';

/// 同步构造、消费时解析。一次展示保留解析结果，坏图恢复由实际来源回调处理。
class WorkCoverProvider extends StreamImageProvider {
  factory WorkCoverProvider(
      {required String key,
      required CoverIdentity? identity,
      required String url,
      Iterable<String> candidates = const [],
      String? exactLocalId,
      String? declarativeTarget,
      CoverOwnerKind? requestCategory,
      Map<String, String>? Function(String)? headersBuilder}) {
    ImageProvider<Object>? resolved;
    return WorkCoverProvider._(() async {
      resolved ??= await resolveWorkCover(
          identity: identity,
          candidates: candidates,
          exactLocalId: exactLocalId,
          declarativeTarget: declarativeTarget,
          fallbackCover: url,
          headersBuilder: headersBuilder,
          requestCategory: requestCategory);
      return loadWorkCoverProvider(resolved);
    }, '$key|${CoverCache.instance.viewRevision}');
  }

  WorkCoverProvider._(super.loadWithProgress, super.imageKey)
      : super.withProgress();

  @override
  bool get cacheRawBytes => false;
}
