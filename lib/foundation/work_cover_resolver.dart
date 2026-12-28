import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:path/path.dart' as p;

import 'app.dart';
import 'cover_identity.dart';
import 'cover_cache.dart';
import 'cover_lifecycle_store.dart';
import 'cover_local_owners.dart';
import 'declarative_identity.dart';
import 'image_loader/stream_image_provider.dart';
import 'local_library.dart';
import 'log.dart';
import '../network/online_image/online_image_manager.dart';
import '../comic_source/declarative/bindings.dart';

Future<(Object, StackTrace)?>? _catalogPreparation;

/// 生命周期关闭前等待共享目录准备结束，避免异步查找重新打开已关闭的业务库。
Future<void> flushWorkCoverPreparation() async {
  while (_catalogPreparation != null) {
    await _catalogPreparation;
  }
}

@visibleForTesting
OnlineImageManager? workCoverImageManagerForTesting;

Future<void> _prepareCatalog(LocalLibraryManager manager) async {
  // 版本和扫描归本地库管理；本层只保留跨页面的根 Zone 与关闭前排空契约。
  while (!manager.isLoaded) {
    final task = _catalogPreparation ??= Zone.root.run(() async {
      try {
        await manager.ensureLoaded();
        return null;
      } catch (error, stack) {
        // 跨错误 Zone 只传结果资料，异常由调用方抛出；否则根错误无法被页面捕获。
        return (error, stack);
      } finally {
        _catalogPreparation = null;
      }
    });
    final failure = await task;
    if (failure != null) Error.throwWithStackTrace(failure.$1, failure.$2);
  }
}

bool _isOnlineCover(String value) {
  final uri = Uri.tryParse(value);
  return uri != null &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty;
}

String? _metadataOnlineCover(LocalLibraryComicItem? item) {
  final text = item?.sourceRowJson;
  if (text == null || text.isEmpty) return null;
  try {
    final data = jsonDecode(text);
    if (data is! Map) return null;
    for (final record in [
      data,
      data['comic'],
      data['comicItem'],
      data['gallery']
    ]) {
      if (record is! Map) continue;
      for (final key in ['cover', 'coverPath', 'coverUrl', 'thumbUrl']) {
        final value = record[key]?.toString().trim() ?? '';
        if (_isOnlineCover(value)) return value;
      }
    }
  } on FormatException {
    // 损坏的旧元数据不影响调用方已有的封面地址。
  }
  return null;
}

CoverIdentity? _localIdentity(LocalLibraryComicItem item) {
  return downloadedCoverIdentity(item);
}

Iterable<String> _downloadIds(CoverIdentity identity) sync* {
  final id = identity.workId;
  if (identity.isLocal) {
    yield 'local_work::$id';
    return;
  }
  final instance = identity.installationId;
  if (instance != null) {
    yield declarativeLocalId(instance, id);
    return;
  }
  switch (identity.sourceKey) {
    case 'jm':
      yield 'jm$id';
    case 'nhentai':
      yield 'nhentai$id';
    case 'pixiv':
      yield 'pixiv$id';
    case 'komiic':
      yield 'komiic$id';
    case 'hitomi':
      yield 'hitomi$id';
    case 'htmanga':
      yield 'Ht$id';
      yield 'ht$id';
    case 'copy_manga':
      yield 'copy_manga-$id';
    default:
      yield id;
  }
}

Future<Future<void> Function()?> _prepareLocalExploreObservation(
    CoverIdentity identity, CoverOwnerKind kind) async {
  try {
    final store = await CoverLifecycleStore.forCurrentRoot();
    final ticket = await store.prepareExploreObservation(identity, kind);
    return () async {
      try {
        await store.commitExploreObservation(ticket);
      } catch (error) {
        LogManager.addLog(
            LogLevel.warning, 'WorkCover', '本地探索封面关联未完成：${error.runtimeType}');
      }
    };
  } catch (error) {
    LogManager.addLog(
        LogLevel.warning, 'WorkCover', '本地探索封面观察未开始：${error.runtimeType}');
    return null;
  }
}

/// 重新定位作品封面，页面只提供身份与旧地址，不保存解析出的绝对路径。
///
/// 来源明确时核对候选元数据；身份未知时只接受精确本地条目 ID。
/// [declarativeTarget] 兼容旧历史仅保存声明式安装实例和作品的引用。
/// [headersBuilder] 仅在需要网络兜底时调用，本地命中不依赖在线源可用性；
/// 返回 null 表示该地址不允许请求，不影响存档和已有本地封面。
Future<ImageProvider<Object>?> resolveWorkCover({
  CoverIdentity? identity,
  required Iterable<String> candidates,
  String? exactLocalId,
  String? declarativeTarget,
  String fallbackCover = '',
  Map<String, String>? Function(String url)? headersBuilder,
  Set<String> rejectedLocalPaths = const {},
  OnlineImageManager? imageManager,
  StreamImageAbortSignal? abortSignal,
  CoverOwnerKind? requestCategory,
}) async {
  // 本地直读没有实体发布；在查目录和文件前捕获清理代际，只有核实命中后
  // 才提交浏览归属。普通搜索/详情以及未知作品身份不增加账本查询。
  final observation = identity != null &&
          (requestCategory == CoverOwnerKind.comicExplore ||
              requestCategory == CoverOwnerKind.illustrationExplore)
      ? _prepareLocalExploreObservation(identity, requestCategory!)
      : null;
  final observeLocalExplore = observation == null ? null : await observation;
  final rejected = {...rejectedLocalPaths};
  Future<ImageProvider<Object>?> fallback() => resolveWorkCover(
      identity: identity,
      candidates: candidates,
      exactLocalId: exactLocalId,
      declarativeTarget: declarativeTarget,
      fallbackCover: fallbackCover,
      headersBuilder: headersBuilder,
      rejectedLocalPaths: rejected,
      imageManager: imageManager,
      abortSignal: abortSignal,
      requestCategory: requestCategory);
  ImageProvider<Object> localProvider(
      ImageProvider<Object> provider, String path) {
    if (provider is FileImage) {
      return _RecoveringWorkFileImage(provider.file, () {
        rejected.add(path);
        return fallback();
      });
    }
    ImageProvider<Object>? active = provider;
    var retry = false;
    return _WorkNetworkCoverProvider(() async {
      if (retry) active = await fallback();
      final result = await loadWorkCoverProvider(active);
      return StreamImageLoadResult(
          stream: result.stream,
          expectedTotalBytes: result.expectedTotalBytes,
          cancel: result.cancel,
          onDecodeFailure: () async {
            rejected.add(path);
            retry = true;
            return true;
          });
    }, 'local_file::recover::$path');
  }

  final manager = LocalLibraryManager();
  LocalLibraryComicItem? local;
  try {
    await _prepareCatalog(manager);
    final declared = parseDeclarativeReference(declarativeTarget ?? '');
    final ids = {
      if (exactLocalId != null) exactLocalId,
      if (identity != null) ..._downloadIds(identity),
      ...candidates,
    };
    for (final found in manager.findCachedCoverCandidates(ids)) {
      final actual =
          identity != null || declared != null ? _localIdentity(found) : null;
      final matches = identity != null
          ? actual == identity
          : found.id == exactLocalId ||
              (declared != null &&
                  actual?.installationId == declared.installationId &&
                  actual?.workId == declared.comicId);
      if (!matches) continue;
      local = found;
      final path = await manager.resolveCoverPathForItem(found);
      if (path != null && path.isNotEmpty && !rejected.contains(path)) {
        if (abortSignal?.isAborted != true) await observeLocalExplore?.call();
        return localProvider(manager.imageProviderForLocalPath(path), path);
      }
    }
  } catch (error) {
    LogManager.addLog(
        LogLevel.warning, 'WorkCover', '本地封面解析失败，尝试已有地址：${error.runtimeType}');
  }

  final retainedIdentity =
      identity ?? (local == null ? null : downloadedCoverIdentity(local));
  try {
    if (retainedIdentity != null &&
        await CoverCache.instance
            .hasRetained(retainedIdentity, rejectedPaths: rejected)) {
      return _WorkNetworkCoverProvider(() async {
        final load = await CoverCache.instance.loadRetained(retainedIdentity,
            rejectedPaths: rejected, requestCategory: requestCategory);
        return load ?? await loadWorkCoverProvider(await fallback());
      }, 'retained-cover::${App.dataPath}::${retainedIdentity.key}::${requestCategory?.name}::${CoverCache.instance.viewRevision}');
    }
  } catch (error) {
    LogManager.addLog(
        LogLevel.warning, 'WorkCover', '保留封面暂不可用，继续查找来源：${error.runtimeType}');
  }
  final cover = fallbackCover.trim();
  if (cover.isNotEmpty && !_isOnlineCover(cover)) {
    try {
      final currentPath =
          identity?.isLocal == true ? localCoverCurrentPath(identity!) : null;
      final pathMatches = identity?.isLocal != true ||
          (currentPath != null &&
              (p.equals(currentPath, cover) || p.isWithin(currentPath, cover)));
      // 本地 UUID 已删除/移动后，旧路径可能属于另一作品，不能绕过定位索引。
      if (pathMatches &&
          !rejected.contains(cover) &&
          await File(cover).exists()) {
        if (abortSignal?.isAborted != true) await observeLocalExplore?.call();
        return localProvider(manager.imageProviderForLocalPath(cover), cover);
      }
    } on FileSystemException {
      // 迁移后的旧路径或暂失权限不能阻止按已核对元数据恢复。
    }
  }
  final url = _isOnlineCover(cover) ? cover : _metadataOnlineCover(local);
  if (url == null) return null;
  if (identity?.installationId != null) {
    final runtime = DeclarativeSources.runtimes[identity!.sourceKey];
    if (runtime == null || runtime.installationId != identity.installationId) {
      return null;
    }
    return runtime.coverProvider(url, identity.workId,
        requestCategory: requestCategory);
  }
  final currentHeaders =
      headersBuilder == null ? const <String, String>{} : headersBuilder(url);
  if (currentHeaders == null) return null;
  // 摘要与异步 loader 使用同一份快照，来源不能中途改动共享 Map 的账号头。
  final headers = Map<String, String>.unmodifiable(currentHeaders);
  // 携带账号凭据的图片请求不能跟随 Location 向另一站点转发凭据。
  final hasCredentials = headers.keys.any((key) => const {
        'cookie',
        'authorization',
        'proxy-authorization'
      }.contains(key.toLowerCase()));
  final entries = headers.entries.toList()
    ..sort((a, b) => a.key.compareTo(b.key));
  final scope = sha256
      .convert(utf8.encode(jsonEncode([
        for (final entry in entries) [entry.key, entry.value],
      ])))
      .toString();
  return _WorkNetworkCoverProvider(
    () => identity == null
        ? (workCoverImageManagerForTesting ?? OnlineImageManager.instance)
            .getImage(url,
                headers: headers,
                followRedirects: !hasCredentials,
                abortSignal: abortSignal)
        : CoverCache.instance.loadNetwork(identity, url,
            headers: headers,
            followRedirects: !hasCredentials,
            manager: imageManager ?? workCoverImageManagerForTesting,
            requestCategory: requestCategory,
            abortSignal: abortSignal),
    'work_cover::${App.dataPath}::$url::$scope::${requestCategory?.name}::${CoverCache.instance.viewRevision}',
  );
}

class _WorkNetworkCoverProvider extends StreamImageProvider {
  _WorkNetworkCoverProvider(
      Future<StreamImageLoadResult> Function() load, String imageKey)
      : super.withProgress(load, imageKey);

  @override
  bool get cacheRawBytes => false;
}

/// 封面适配保留实际来源的取消/坏图恢复回调，不额外缓存编码字节。
Future<StreamImageLoadResult> loadWorkCoverProvider(
    ImageProvider<Object>? provider) async {
  if (provider is _RecoveringWorkFileImage) return provider.read();
  if (provider is StreamImageProvider) {
    return provider.loadWithProgress != null
        ? await provider.loadWithProgress!()
        : StreamImageLoadResult(stream: await provider.loader!());
  }
  if (provider is FileImage) {
    return StreamImageLoadResult(
        stream: provider.file.openRead(),
        expectedTotalBytes: await provider.file.length());
  }
  throw StateError('暂无可用封面');
}

/// 普通文件保留 Flutter 原有文件 buffer 解码，只有坏图才读取其它来源。
class _RecoveringWorkFileImage extends FileImage {
  _RecoveringWorkFileImage(super.file, this.fallback);
  final Future<ImageProvider<Object>?> Function() fallback;
  final _recovery = _FileCoverRecovery();

  Future<StreamImageLoadResult> read() async {
    if (_recovery.rejected) return loadWorkCoverProvider(_recovery.replacement);
    return StreamImageLoadResult(
        stream: file.openRead(),
        expectedTotalBytes: await file.length(),
        onDecodeFailure: () async {
          _recovery.rejected = true;
          _recovery.replacement = await fallback();
          return _recovery.replacement != null;
        });
  }

  @override
  ImageStreamCompleter loadImage(FileImage key, ImageDecoderCallback decode) =>
      MultiFrameImageStreamCompleter(codec: _decode(decode), scale: scale);

  Future<ui.Codec> _decode(ImageDecoderCallback decode) async {
    try {
      return await decode(await ui.ImmutableBuffer.fromFilePath(file.path));
    } catch (_) {
      final replacement = await fallback();
      if (replacement == null) rethrow;
      final result = await loadWorkCoverProvider(replacement);
      final bytes = BytesBuilder(copy: false);
      try {
        await for (final chunk in result.stream) {
          bytes.add(chunk);
        }
        return await decode(
            await ui.ImmutableBuffer.fromUint8List(bytes.takeBytes()));
      } finally {
        await result.cancel?.call();
      }
    }
  }
}

class _FileCoverRecovery {
  ImageProvider<Object>? replacement;
  bool rejected = false;
}
