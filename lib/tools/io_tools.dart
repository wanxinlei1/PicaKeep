// ignore_for_file: depend_on_referenced_packages

import 'dart:io';
import 'dart:math';

import 'package:flutter/painting.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cache_file_inventory.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_cache_guard.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/image_loader/base_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/derived_image_store.dart';
import 'package:picakeep/foundation/image_pipeline/background_image_preparer.dart';
import 'package:picakeep/foundation/cover_thumbnail_cache.dart';
import 'package:picakeep/foundation/local_cover_cache.dart';
import 'package:picakeep/foundation/online_cover_pin_store.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:path/path.dart' as p;

String bytesLengthToReadableSize(int length, {bool useBase2 = false}) {
  const suffixes = ["B", "KB", "MB", "GB", "TB", "PB"];
  const suffixesBase2 = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"];

  if (length == 0) return "0 B";

  var i = (log(length) / (useBase2 ? log(1024) : log(1000))).floor();
  var result = length / pow(useBase2 ? 1024 : 1000, i);
  var suffix = useBase2 ? suffixesBase2[i] : suffixes[i];

  return "${result.toStringAsFixed(2)} $suffix";
}

Future<void> openUrl(String url) async {
  // Placeholder - implement with url_launcher if needed
}

Future<bool> isOnline() async {
  try {
    final result = await InternetAddress.lookup('example.com');
    return result.isNotEmpty && result[0].rawAddress.isNotEmpty;
  } on SocketException catch (_) {
    return false;
  }
}

Future<void> safeCreateDirectory(Directory dir) async {
  if (!dir.existsSync()) {
    await dir.create(recursive: true);
  }
}

/// 清理全部可回收缓存，或只清理扫描器定义的一个物理用途。
/// 一类本地展示、恢复状态未知的封面与正在使用的文件始终由守卫保护。
Future<void> eraseCache({String? purpose}) async {
  final dataRoot = App.dataPath;
  final cacheRoot = App.cachePath;
  await CoverCache.instance.initialize();
  await OnlineCoverPinStore.instance.pinnedPaths();
  if (App.dataPath != dataRoot || App.cachePath != cacheRoot) return;
  final audit = CacheDeletionAudit();
  if (purpose != null) {
    CoverCache.instance.invalidateViewIdentity();
    // 单项删除仍限本用途；取消在飞票据覆盖全部封面，防清理后的迟到写回。
    await (await CoverLifecycleStore.forCurrentRoot())
        .invalidateEntityPublications();
  }
  DerivedImageStore.invalidateWithin(p.join(dataRoot, 'cache'));
  DerivedImageStore.invalidateWithin(cacheRoot);
  CoverThumbnailCache.invalidatePendingPublications();
  LocalCoverCache.invalidatePendingPublications();
  RemoteLibraryDataSource.invalidateCachePublications();
  BackgroundImagePreparer.instance.invalidate();
  BaseImageProvider.clearCache();
  final imageCache = PaintingBinding.instance.imageCache;
  imageCache.clear();
  imageCache.clearLiveImages();
  if (purpose == null) await CoverCache.instance.clear();
  if (App.dataPath != dataRoot || App.cachePath != cacheRoot) return;

  bool protected(String path) =>
      DerivedImageStore.isPathLeased(path) ||
      RemoteLibraryDataSource.isCacheFileProtected(path) ||
      OnlineCoverPinStore.instance.isProtected(path) ||
      CoverCacheGuard.metadataPaths.contains(CoverCacheGuard.key(path));

  bool onlineMetadata(String path) =>
      p.isWithin(
          p.join(cacheRoot, 'online_images'), p.normalize(p.absolute(path))) &&
      path.endsWith('.json');

  Future<void> remove(File file) async {
    if (protected(file.path) ||
        onlineMetadata(file.path) ||
        (purpose != null && cacheFilePurpose(file.path) != purpose)) {
      return;
    }
    // 已接管实体的删除权限只由账本判断；false 不能退回裸文件删除。
    final size = await file.length();
    final managed = await CoverCacheGuard.delete(file.path, manual: true);
    if (managed == true) {
      audit.record('managed-entity', size);
      return;
    }
    if (managed == null &&
        !protected(file.path) &&
        App.dataPath == dataRoot &&
        App.cachePath == cacheRoot) {
      await file.delete();
      audit.record('cache-file', size);
      final metadata = File('${p.withoutExtension(file.path)}.json');
      if (onlineMetadata(metadata.path) &&
          !protected(metadata.path) &&
          !CoverCacheGuard.isManaged(metadata.path) &&
          App.dataPath == dataRoot &&
          App.cachePath == cacheRoot &&
          await FileSystemEntity.type(metadata.path, followLinks: false) ==
              FileSystemEntityType.file &&
          !await file.exists()) {
        final metadataSize = await metadata.length();
        await metadata.delete();
        audit.record('metadata', metadataSize);
      }
    }
  }

  LocalCoverCache.installLegacyProtection();
  final cacheDirectories = <Directory>[
    Directory(cacheRoot),
    Directory('$dataRoot${Platform.pathSeparator}local_library_cache'
        '${Platform.pathSeparator}covers${Platform.pathSeparator}thumbs'),
    Directory(
      '$dataRoot${Platform.pathSeparator}cache',
    ),
    Directory(p.join(dataRoot, 'cover_lifecycle', 'files')),
    for (final root in CoverCacheGuard.legacyLocalRoots) Directory(root),
  ];

  final uniqueDirectories = <String, Directory>{};
  for (final directory in cacheDirectories) {
    uniqueDirectories[CoverCacheGuard.key(directory.path)] = directory;
  }

  for (final cacheDirectory in uniqueDirectories.values) {
    if (await FileSystemEntity.type(cacheDirectory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      continue;
    }

    await for (final entity
        in cacheDirectory.list(recursive: true, followLinks: false)) {
      if (App.dataPath != dataRoot || App.cachePath != cacheRoot) return;
      if (entity is! File || protected(entity.path)) {
        continue;
      }
      final canonical = p.normalize(p.absolute(entity.path));
      if (!p.isWithin(
          p.normalize(p.absolute(cacheDirectory.path)), canonical)) {
        continue;
      }
      try {
        await remove(entity);
      } catch (_) {}
    }
  }
  final registered = await LocalCoverCache.registeredReproduciblePaths();
  final coverRoot = p.join(dataRoot, 'local_library_cache', 'covers');
  for (final path in registered) {
    if (App.dataPath != dataRoot ||
        App.cachePath != cacheRoot ||
        !p.isWithin(coverRoot, path) ||
        protected(path)) {
      continue;
    }
    try {
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.file) {
        await remove(File(path));
      }
    } catch (_) {}
  }
  const purposeTokens = {
    'cover': 'cover',
    'workspace': 'workspace',
    'readerTile': 'reader-tile',
    'readerLevel': 'reader-level',
    'preview': 'preview',
    'original': 'original',
    'other': 'other',
  };
  final operation =
      purpose == null ? 'all' : 'purpose-${purposeTokens[purpose] ?? 'other'}';
  audit.writeLog('CacheCleanup', operation: operation);
  App.notifyLocalDataChanged();
}
