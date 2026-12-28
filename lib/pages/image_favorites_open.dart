import 'package:flutter/material.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/def.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/image_favorites.dart';
import 'package:picakeep/foundation/local_favorites.dart' show FavoriteType;
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/privileged_storage_access.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart'
    show buildOnlineComicPage, resolveOnlineTargetSpec;
import 'package:picakeep/pages/online_comic/komiic_comic_page_v2.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart'
    show ComicReadingPage, LocalReadingData;

/// 图片收藏点击后的打开目标（决策层结果）。
sealed class ImageFavoriteOpenTarget {
  const ImageFavoriteOpenTarget();
}

/// 可打开的页面：本地 / 远程 / 已下载 / 在线详情页统一走这里。
class ImageFavoriteOpenPage extends ImageFavoriteOpenTarget {
  const ImageFavoriteOpenPage(this.build, {required this.kind});

  final Widget Function() build;

  /// 'downloaded' | 'local_album' | 'local_archive' |
  /// 'local_library' | 'remote' | 'online_detail'
  final String kind;
}

/// 无法打开：给用户可读原因，不构造空白阅读页。
class ImageFavoriteOpenUnavailable extends ImageFavoriteOpenTarget {
  const ImageFavoriteOpenUnavailable(this.reason);

  final String reason;
}

const String _localMissingMessage =
    '本地文件已不存在或已被移动（该图片所属的本地漫画不在资料库中）';
const String _remoteUnavailableMessage = '远程服务未配置或当前不可用，无法定位该作品';
const String _galleryUnavailableMessage = '画廊链接不可用：该图片所属作品无法从图片收藏打开';
const String _onlineIdUnavailableMessage =
    '该图片所属作品的在线标识不可用，无法从图片收藏打开；请从来源列表重新进入';
const String _unknownTargetMessage = '无法定位该图片所属的作品';
const String _missingWorkIdMessage = '缺少作品标识，无法定位该图片所属的作品';

const List<String> _localIdPrefixes = <String>[
  'local_work::',
  'local_album::',
  'local_archive::',
  'local_download::',
];

bool isLocalImageFavoriteId(String value) {
  final normalized = value.trim();
  return _localIdPrefixes.any(normalized.startsWith);
}

/// 候选 id：若 otherInfo 恰好带 comicId 则优先，否则从 `<sourceKey>-<id>` /
/// downloadId 反推。顺序稳定、去空、去重。
@visibleForTesting
List<String> imageFavoriteCandidateIds(ImageFavorite image) {
  final candidates = <String>[];
  final sourceKey = image.otherInfo['sourceKey']?.toString().trim() ?? '';

  void add(Object? value) {
    final candidate = value?.toString().trim() ?? '';
    if (candidate.isNotEmpty && !candidates.contains(candidate)) {
      candidates.add(candidate);
    }
  }

  add(image.otherInfo['comicId']);
  add(image.otherInfo['downloadId']);
  add(image.id);

  final id = image.id.trim();
  if (sourceKey.isNotEmpty && id.startsWith('$sourceKey-')) {
    add(id.substring(sourceKey.length + 1));
  }

  for (final candidate in List<String>.of(candidates)) {
    if (candidate.startsWith('remote::') &&
        candidate.length > 'remote::'.length) {
      add(candidate.substring('remote::'.length));
    }
  }

  return candidates;
}

/// 作品原始标识：comicId（历史/外部数据）优先，否则剥离 `<sourceKey>-`，
/// 再否则返回 image.id。空串返回 null。
@visibleForTesting
String? imageFavoriteComicId(ImageFavorite image) {
  final explicit = image.otherInfo['comicId']?.toString().trim() ?? '';
  if (explicit.isNotEmpty) {
    return explicit;
  }
  final sourceKey = image.otherInfo['sourceKey']?.toString().trim() ?? '';
  final id = image.id.trim();
  if (sourceKey.isNotEmpty &&
      id.startsWith('$sourceKey-') &&
      id.length > sourceKey.length + 1) {
    return id.substring(sourceKey.length + 1);
  }
  return id.isEmpty ? null : id;
}

/// 本地条目文件存在性预判。
///
/// 走 [PrivilegedStorageAccess]（内部已 catch 并返回 false），不用
/// `localStorageExists` 直接判死——它在 root/Shizuku 下可能假阴性。
@visibleForTesting
Future<bool> localImageFavoriteFilesExist(LocalLibraryComicItem item) async {
  final path = item.fileSystemPath?.trim() ?? '';
  if (path.isEmpty) {
    return false;
  }
  if (item.isArchiveItem) {
    return await PrivilegedStorageAccess.fileExists(path);
  }
  if (item.itemId.startsWith('local_album::')) {
    return await PrivilegedStorageAccess.directoryExists(path);
  }
  // 单图产物 / 已下载页条目：可能是文件，也可能是目录。
  return await PrivilegedStorageAccess.fileExists(path) ||
      await PrivilegedStorageAccess.directoryExists(path);
}

/// 本地命中后的目标构造：存在性失败返回 Unavailable，否则返回本地阅读页。
@visibleForTesting
Future<ImageFavoriteOpenTarget> buildLocalImageFavoriteTarget(
    LocalLibraryComicItem item, ImageFavorite image) async {
  final exists = await localImageFavoriteFilesExist(item);
  final isDirectoryAlbum = item.itemId.startsWith('local_album::');
  // 目录专辑 false 可能是权限假阴性：仍打开，由阅读器「列页为空」文案兜底；
  // zip / 单图 / 已下载页 false 则直接给明确提示，避免空白阅读器。
  if (!exists && !isDirectoryAlbum) {
    return const ImageFavoriteOpenUnavailable(_localMissingMessage);
  }
  return ImageFavoriteOpenPage(
    () => item.createReadingPage(ep: image.ep, page: image.page),
    kind: isDirectoryAlbum
        ? 'local_album'
        : item.isArchiveItem
            ? 'local_archive'
            : 'local_library',
  );
}

typedef ImageFavoritePageOpener = Future<ImageFavoriteOpenTarget?> Function(
    ImageFavorite image, List<String> candidates);

Future<bool> _defaultIsDownloaded(String id) async {
  if (id.trim().isEmpty) {
    return false;
  }
  try {
    await DownloadManager().init();
    return DownloadManager().isExists(id);
  } catch (_) {
    return false;
  }
}

Future<ImageFavoriteOpenTarget?> _defaultOpenLocal(
    ImageFavorite image, List<String> candidates) async {
  try {
    final item = await LocalLibraryManager().findByCandidates(candidates);
    if (item == null) {
      return null;
    }
    return await buildLocalImageFavoriteTarget(item, image);
  } catch (_) {
    return null;
  }
}

Future<ImageFavoriteOpenTarget?> _defaultOpenRemote(
    ImageFavorite image, List<String> candidates,
    RemoteLibraryClient? remoteClient) async {
  try {
    final client = remoteClient ?? RemoteLibraryClient.tryFromCurrentSettings();
    if (client == null) {
      return null;
    }
    final item = await client.findItemByCandidates(candidates, fetchDetail: true);
    if (item == null) {
      return null;
    }
    return ImageFavoriteOpenPage(
      () => ComicReadingPage(
        RemoteLibraryReadingData(item: item),
        image.page,
        item.hasMultipleEpisodes ? image.ep : 0,
      ),
      kind: 'remote',
    );
  } catch (_) {
    return null;
  }
}

FavoriteType? _favoriteTypeForSourceKey(String sourceKey) {
  switch (sourceKey.trim().toLowerCase()) {
    case 'jm':
      return FavoriteType.jm;
    case 'ehentai':
      return FavoriteType.ehentai;
    case 'nhentai':
      return FavoriteType.nhentai;
    case 'picacg':
      return FavoriteType.picacg;
    case 'pixiv':
      return FavoriteType.pixiv;
    case 'komiic':
      return FavoriteType.komiic;
  }
  return null;
}

/// 在线兜底用的原始标识候选。
///
/// 优先取「已剥离 `<sourceKey>-`」的候选（image.id 形态），避免 downloadId
/// 里的短形态抢先命中；没有剥离结果时退回 comicId/downloadId，保证旧行兼容。
List<String> _onlineRawCandidates(ImageFavorite image, List<String> candidates) {
  final sourceKey = image.otherInfo['sourceKey']?.toString().trim() ?? '';
  final stripped = <String>[];
  if (sourceKey.isNotEmpty) {
    for (final candidate in candidates) {
      if (candidate.startsWith('$sourceKey-') &&
          candidate.length > sourceKey.length + 1) {
        stripped.add(candidate.substring(sourceKey.length + 1).trim());
      }
    }
  }
  if (stripped.any((value) => value.isNotEmpty)) {
    return stripped.where((value) => value.isNotEmpty).toList(growable: false);
  }
  final fallback = <String>[
    image.otherInfo['downloadId']?.toString().trim() ?? '',
    imageFavoriteComicId(image) ?? '',
  ];
  return fallback.where((value) => value.isNotEmpty).toSet().toList();
}

String _stripComicPrefix(String value, FavoriteType type) {
  var raw = value.trim();
  final prefixes = <String>[
    if (type == FavoriteType.jm) 'jm',
    if (type == FavoriteType.nhentai) 'nhentai',
    if (type == FavoriteType.pixiv) 'pixiv',
  ];
  for (final prefix in prefixes) {
    if (raw.toLowerCase().startsWith(prefix) && raw.length > prefix.length) {
      raw = raw
          .substring(prefix.length)
          .replaceFirst(RegExp(r'^[-_]+'), '')
          .trim();
    }
  }
  return raw;
}

String _komiicRawId(ImageFavorite image, List<String> candidates) {
  final sourceKey = image.otherInfo['sourceKey']?.toString().trim() ?? '';
  final rawCandidates = _onlineRawCandidates(image, candidates);
  for (final value in rawCandidates) {
    var raw = value.trim();
    if (raw.toLowerCase().startsWith('komiic') && raw.length > 6) {
      raw = raw
          .substring(6)
          .replaceFirst(RegExp(r'^[-_]+'), '')
          .trim();
    }
    if (raw.isNotEmpty) {
      return raw;
    }
  }
  if (sourceKey.toLowerCase() == 'komiic') {
    final comicId = imageFavoriteComicId(image);
    if (comicId != null && comicId.trim().isNotEmpty) {
      return comicId.trim();
    }
  }
  return '';
}

/// 纯决策 + 可注入依赖；测试不碰真实设备/网络。
Future<ImageFavoriteOpenTarget> resolveImageFavoriteOpenTarget(
  ImageFavorite image, {
  Future<bool> Function(String downloadId)? isDownloaded,
  ImageFavoritePageOpener? openLocal,
  ImageFavoritePageOpener? openRemote,
  RemoteLibraryClient? remoteClient,
}) async {
  final candidates = imageFavoriteCandidateIds(image);
  if (candidates.isEmpty) {
    return const ImageFavoriteOpenUnavailable(_missingWorkIdMessage);
  }

  final sourceKey = image.otherInfo['sourceKey']?.toString().trim() ?? '';
  final rawDownloadId = image.otherInfo['downloadId']?.toString().trim() ?? '';
  final downloadId = rawDownloadId.isNotEmpty ? rawDownloadId : image.id.trim();

  // 1. 已下载回归：download.db 真 id 保持原 LocalReadingData 路径。
  final downloadedCheck = isDownloaded ?? _defaultIsDownloaded;
  if (downloadId.isNotEmpty && await downloadedCheck(downloadId)) {
    final rawEps = image.otherInfo['eps'];
    final epsList =
        rawEps is List ? rawEps.map((e) => e.toString()).toList() : const <String>[];
    final eps = <String, String>{
      for (var i = 0; i < epsList.length; i++) '${i + 1}': epsList[i],
    };
    final data = LocalReadingData(
      title: image.title,
      id: image.id,
      downloadId: downloadId,
      sourceKey: sourceKey,
      hasEp: eps.isNotEmpty,
      comicType: ComicType.other,
      eps: eps.isEmpty ? null : eps,
    );
    return ImageFavoriteOpenPage(
      () => ComicReadingPage(data, image.page, image.ep),
      kind: 'downloaded',
    );
  }

  // 2. 本地库命中（本地优先）。
  final localOpener = openLocal ?? _defaultOpenLocal;
  final localTarget = await localOpener(image, candidates);
  if (localTarget != null) {
    return localTarget;
  }

  // 3. 远程库。
  final isRemote = sourceKey == 'remote_library' ||
      candidates.any((candidate) => candidate.startsWith('remote::'));
  if (isRemote) {
    final remoteOpener =
        openRemote ?? (img, ids) => _defaultOpenRemote(img, ids, remoteClient);
    final remoteTarget = await remoteOpener(image, candidates);
    if (remoteTarget != null) {
      return remoteTarget;
    }
  }

  // 4. 在线详情兜底。
  final type = _favoriteTypeForSourceKey(sourceKey);
  if (type != null) {
    if (type == FavoriteType.komiic) {
      final raw = _komiicRawId(image, candidates);
      if (raw.isNotEmpty) {
        return ImageFavoriteOpenPage(
          () => KomiicComicPageV2(raw),
          kind: 'online_detail',
        );
      }
      return const ImageFavoriteOpenUnavailable(_onlineIdUnavailableMessage);
    }
    for (final value in _onlineRawCandidates(image, candidates)) {
      final raw = _stripComicPrefix(value, type);
      if (raw.isEmpty) {
        continue;
      }
      final spec = resolveOnlineTargetSpec(raw, type);
      if (spec == null) {
        continue;
      }
      final page = buildOnlineComicPage(spec);
      if (page == null) {
        continue;
      }
      return ImageFavoriteOpenPage(() => page, kind: 'online_detail');
    }
    if (type == FavoriteType.ehentai) {
      return const ImageFavoriteOpenUnavailable(_galleryUnavailableMessage);
    }
  }

  // 5. 都不命中：按来源区分文案。
  if (candidates.any(isLocalImageFavoriteId)) {
    return const ImageFavoriteOpenUnavailable(_localMissingMessage);
  }
  if (isRemote) {
    return const ImageFavoriteOpenUnavailable(_remoteUnavailableMessage);
  }
  if (type != null) {
    return const ImageFavoriteOpenUnavailable(_onlineIdUnavailableMessage);
  }
  return const ImageFavoriteOpenUnavailable(_unknownTargetMessage);
}

/// 唯一 push 入口；不可用时在当前 context 弹 SnackBar。
Future<void> openImageFavorite(BuildContext context, ImageFavorite image) async {
  try {
    final override = debugImageFavoriteResolver;
    final target = override != null
        ? await override(image)
        : await resolveImageFavoriteOpenTarget(image);
    if (!context.mounted) {
      return;
    }
    switch (target) {
      case ImageFavoriteOpenPage(:final build):
        App.pushInner(() {
          try {
            return build();
          } catch (e) {
            // 路由 build 阶段禁止 showSnackBar（会同步 setState，Flutter 抛
            // "showSnackBar() cannot be called during build"）；返回错误占位页，
            // 不放空白 SizedBox，也不在 build 里弹提示。
            return Scaffold(
              appBar: AppBar(),
              body: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.error_outline, size: 48),
                      const SizedBox(height: 12),
                      Text('打开失败：$e', textAlign: TextAlign.center),
                      const SizedBox(height: 12),
                      FilledButton(
                        onPressed: () =>
                            Navigator.of(App.globalContext!).maybePop(),
                        child: const Text('返回'),
                      ),
                    ],
                  ),
                ),
              ),
            );
          }
        });
      case ImageFavoriteOpenUnavailable(:final reason):
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(reason)),
        );
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('打开失败：$e')),
      );
    }
  }
}

/// 测试接缝：非 null 时优先使用，Widget 测试用它替换真实本地库/远程库查询。
@visibleForTesting
Future<ImageFavoriteOpenTarget> Function(ImageFavorite)?
    debugImageFavoriteResolver;
