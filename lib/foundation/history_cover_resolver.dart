import 'package:flutter/painting.dart';

import 'cover_identity.dart';
import 'cover_lifecycle_store.dart';
import 'cover_owner_bindings.dart';
import 'history.dart';
import 'work_cover_resolver.dart';
import '../tools/history_cover.dart';

CoverIdentity? _historyIdentity(History item) {
  final registered = historyCoverOwnerIdentity(item.type.value, item.target);
  if (registered != null) return registered;
  if (item.type == HistoryType.other || item.type == HistoryType.localAlbum) {
    return null;
  }
  var target = item.target.trim();
  if (target.startsWith('local_download::')) {
    target = target.substring(target.lastIndexOf('::') + 2);
  }
  final source = item.type.name == 'other'
      ? comicSourceForHistory(item)?.key
      : item.type.name;
  return source == null ? null : CoverIdentity.fromSource(source, target);
}

/// 历史与「我」页共用的适配入口：旧路径只作兜底，不压过当前下载封面。
Future<ImageProvider<Object>?> resolveHistoryCover(History item) =>
    resolveWorkCover(
      identity: _historyIdentity(item),
      candidates: item.candidateDownloadIds(),
      exactLocalId: item.target,
      declarativeTarget: item.target,
      fallbackCover: item.cover,
      requestCategory: CoverOwnerKind.history,
      headersBuilder: (_) => historyCoverHeaders(item),
    );
