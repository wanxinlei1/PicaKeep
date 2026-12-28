import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' hide Row;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/privileged_storage_access.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';
import 'package:picakeep/foundation/image_loader/reader_resolved_original.dart';

import '../base.dart';
import 'app.dart';
import 'archive/archive_episode_builder.dart';
import 'archive/archive_image_provider.dart';
import 'archive/archive_models.dart';
import 'archive/archive_password_store.dart';
import 'archive/archive_reading_service.dart';
import 'download_model.dart';
import 'cover_local_owners.dart';
import 'cover_cache.dart';
import 'cover_identity.dart';
import 'cover_lifecycle_store.dart';
import 'cover_owner_bindings.dart';
import 'directory_size_reader.dart';
import 'download_author_resolver.dart';
import 'download_directory_migration.dart'
    show
        kDownloadMigrationPartialSuffix,
        kDownloadMigrationShortPartialPrefix;
import 'download_migration_controller.dart'
    show downloadMigrationOnVerifiedMove;
import 'download_root.dart';
import 'download_snapshot_reader.dart';
import 'cover_thumbnail_cache.dart';
import 'local_cover_cache.dart';
import 'illust_cover_diagnostics.dart';
import 'local_data_source.dart';
import 'local_favorites.dart';
import 'local_library_settings.dart';
import 'local_trash_store.dart';
import 'migration_background_io.dart';
import 'log.dart';
import 'pixiv_download_root.dart';
import 'pixiv_download_naming.dart' show pixivDownloadDirSettingIndex;
import 'pixiv_library.dart';
import 'pixiv_library_locations.dart';
import 'pixiv_library_merge_gate.dart';
import 'venera_import_marker.dart';
import 'image_pipeline/image_background_notifications.dart';
import 'image_pipeline/reader_page_source.dart';

part 'local_library_manager_settings.dart';
part 'local_library_query.dart';
part 'local_library_cover.dart';
part 'local_library_archive.dart';
part 'local_library_scan.dart';
part 'local_library_static.dart';
part 'local_library_cover_owners.dart';

const _localTrashDirectoryName = '.picakeep_trash';

/// 路径是否落在 Pixiv 库合并（admission/hold/journal）保护的源/目标根内。
/// 仅用于派生缓存/扫描发布：这些不是权威用户资料，未安装 guard 时不作额外
/// 阻断；权威写入口仍由 `PixivLibraryMergeGate.ensureWritersAllowed` fail-closed。
bool _pixivMergeProtectsLocalPath(String path) {
  final value = path.trim();
  if (value.isEmpty) return false;
  final gate = PixivLibraryMergeGate.instance;
  if (!gate.isGuardInstalled) return false;
  final normalized = p.normalize(p.absolute(value));
  // 与 C gate 的根相关性口径一致（含祖先路径、损坏 journal 保守处理）。
  if (PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(normalized)) {
    return true;
  }
  if (gate.isBlocked(normalized)) return true;
  return false;
}

void _ensurePixivMergeLocalWriteAllowed(String path, String operation) {
  if (!_pixivMergeProtectsLocalPath(path)) return;
  throw PixivLibraryMergeBlocked(
    'Pixiv 库合并进行中，暂不写入/发布相关本地库资料：$path',
    path: path,
    operation: operation,
    reason: 'merge-related-local-scope',
  );
}

/// 在飞 barrier reader（扫描/封面同步）里的写调用要正常收尾：merge writer
/// 会等待 reader 全部退出；若这里抛错等于打断既有 reader。新开始的扫描/
/// 封面同步入口已被 runShared 拒绝，不会到达此处的写路径。
bool _pixivMergeAllowsInFlightReader(String path) {
  final gate = PixivLibraryMergeGate.instance;
  if (!gate.isGuardInstalled) return true;
  if (!_pixivMergeProtectsLocalPath(path)) return true;
  return PixivLibraryMergeBarrier.instance.hasActiveReader;
}

enum LocalLibrarySourceKind {
  currentDownload,
  originalDownload,
  customPath,
}

enum ManagedSourceAccessRequirement {
  ok,
  shizukuPermissionMissing,
  rootRequired,
}

class LocalLibrarySource {
  const LocalLibrarySource({
    required this.id,
    required this.title,
    required this.path,
    required this.kind,
    this.collectionShellEnabled = false,
  });

  final String id;
  final String title;
  final String path;
  final LocalLibrarySourceKind kind;
  final bool collectionShellEnabled;

  bool get isCustom => kind == LocalLibrarySourceKind.customPath;

  bool get isManagedDownload => !isCustom;

  bool get supportsCollectionShell => isCustom;
}

class LocalLibraryStorageEntry {
  const LocalLibraryStorageEntry({
    required this.id,
    required this.title,
    required this.path,
    required this.sizeMb,
    required this.comicCount,
    required this.children,
    required this.source,
  });

  final String id;
  final String title;
  final String path;
  final double sizeMb;
  final int comicCount;
  final List<LocalLibraryStorageChildEntry> children;
  final LocalLibrarySource source;
}

class LocalLibraryStorageChildEntry {
  const LocalLibraryStorageChildEntry({
    required this.id,
    required this.title,
    required this.path,
    required this.sizeMb,
    required this.sourceDisplayName,
  });

  final String id;
  final String title;
  final String path;
  final double sizeMb;
  final String sourceDisplayName;
}

class _LocalDirectoryEntry {
  const _LocalDirectoryEntry({
    required this.name,
    required this.path,
    required this.isDirectory,
  });

  final String name;
  final String path;
  final bool isDirectory;
}

class _LocalAlbumScanResult {
  const _LocalAlbumScanResult({
    required this.children,
    required this.totalSize,
  });

  final List<LocalLibraryStorageChildEntry> children;
  final double totalSize;
}

class _CollectionShellEpisode {
  const _CollectionShellEpisode({
    required this.title,
    required this.files,
  });

  final String title;
  final List<String> files;
}

class _LocalLibraryCachedItem {
  const _LocalLibraryCachedItem({
    this.coverPath,
    this.episodeFiles = const <int, List<String>>{},
  });

  final String? coverPath;
  final Map<int, List<String>> episodeFiles;

  factory _LocalLibraryCachedItem.fromJson(Map<String, dynamic> json) {
    final episodes = <int, List<String>>{};
    final rawEpisodes = json['episodeFiles'];
    if (rawEpisodes is Map) {
      for (final entry in rawEpisodes.entries) {
        final key = int.tryParse(entry.key.toString());
        final value = entry.value;
        if (key != null && value is List) {
          episodes[key] = value.map((e) => e.toString()).toList();
        }
      }
    }
    final cover = json['coverPath']?.toString().trim();
    return _LocalLibraryCachedItem(
      coverPath: cover == null || cover.isEmpty ? null : cover,
      episodeFiles: episodes,
    );
  }

  Map<String, dynamic> toJson() => {
        'coverPath': coverPath,
        'episodeFiles': {
          for (final entry in episodeFiles.entries)
            entry.key.toString(): entry.value,
        },
      };
}

class _LocalLibrarySourceCache {
  _LocalLibrarySourceCache(this.file, this.items);

  // v1 trimmed directory identities and may contain another directory's files.
  static const version = 2;

  final File file;
  final Map<String, _LocalLibraryCachedItem> items;

  _LocalLibraryCachedItem? itemFor(String rawId, String directoryPath) {
    return items[_cacheItemKey(rawId, directoryPath)];
  }

  void setItem(
    String rawId,
    String directoryPath,
    _LocalLibraryCachedItem item,
  ) {
    items[_cacheItemKey(rawId, directoryPath)] = item;
  }

  /// 清除所有"无封面"标记（coverPath == noCoverSentinel），使下次加载重新探测。
  /// 用于用户主动刷新/重扫——可能手动添加了封面文件。
  bool clearNoCoverSentinels() {
    bool changed = false;
    final keysToUpdate = <String>[];
    for (final entry in items.entries) {
      if (entry.value.coverPath == LocalLibraryManager.noCoverSentinel) {
        keysToUpdate.add(entry.key);
      }
    }
    for (final key in keysToUpdate) {
      final existing = items[key]!;
      items[key] = _LocalLibraryCachedItem(
        coverPath: null,
        episodeFiles: existing.episodeFiles,
      );
      changed = true;
    }
    return changed;
  }

  Future<void> save() async {
    try {
      await file.parent.create(recursive: true);
      await file.writeAsString(
        jsonEncode({
          'version': version,
          'items': {
            for (final entry in items.entries) entry.key: entry.value.toJson(),
          },
        }),
        flush: true,
      );
    } catch (_) {}
  }

  static String _cacheItemKey(String rawId, String directoryPath) {
    final id = rawId.trim();
    final path = directoryPath;
    if (id.isNotEmpty && path.isNotEmpty) {
      return 'id::$id::path::$path';
    }
    if (id.isNotEmpty) {
      return 'id::$id';
    }
    return 'path::$path';
  }
}

class LocalLibraryRestoredFileMetadata {
  const LocalLibraryRestoredFileMetadata({
    required this.episodeFiles,
    required this.coverPath,
    required this.sizeMb,
    required this.downloadedEps,
    required this.eps,
  });

  final Map<int, List<String>> episodeFiles;
  final String? coverPath;
  final double sizeMb;
  final List<int> downloadedEps;
  final List<String> eps;
}

class LocalLibraryComicItem extends DownloadedItem {
  LocalLibraryComicItem({
    required this.itemId,
    required this.originalId,
    required DownloadType type,
    required String name,
    required String subTitle,
    required List<String> tags,
    required String sourceDisplayName,
    required String fileSystemPath,
    required this.episodeFiles,
    required List<int> downloadedEps,
    required List<String> eps,
    required String? localCoverPath,
    required bool localStorageExists,
    required bool canDelete,
    required this.aliases,
    this.favoriteTarget,
    this.comicSize,
    this.sourceDbPath,
    this.sourceDbId,
    this.sourceDirectory,
    this.sourceDbRowId,
    this.sourceRowJson,
    this.sourceRowTimeMillis,
  })  : _type = type,
        _name = name,
        _subTitle = subTitle,
        _tags = tags,
        _sourceDisplayName = sourceDisplayName,
        _fileSystemPath = fileSystemPath,
        _downloadedEps = downloadedEps,
        _eps = eps,
        _localCoverPath = localCoverPath,
        _sourceCachedCoverPath = localCoverPath,
        _localStorageExists = localStorageExists,
        _canDelete = canDelete;

  final String itemId;
  final String originalId;
  final DownloadType _type;
  final String _name;
  final String _subTitle;
  final List<String> _tags;
  final String _sourceDisplayName;
  final String _fileSystemPath;
  final Map<int, List<String>> episodeFiles;
  final List<int> _downloadedEps;
  final List<String> _eps;
  String? _localCoverPath;
  // 保留本次元数据快照的路径；运行时解析回写不能冒充已落盘状态。
  final String? _sourceCachedCoverPath;
  String? _coverSourceFingerprint;
  final bool _localStorageExists;
  final bool _canDelete;
  final List<String> aliases;
  final String? favoriteTarget;
  final String? sourceDbPath;
  final String? sourceDbId;
  final String? sourceDirectory;
  final int? sourceDbRowId;
  final String? sourceRowJson;
  final int? sourceRowTimeMillis;

  @override
  double? comicSize;

  @override
  DownloadType get type => _type;

  @override
  String get name => _name;

  @override
  List<String> get eps => _eps;

  @override
  List<int> get downloadedEps => _downloadedEps;

  @override
  String get id => itemId;

  @override
  String get subTitle => _subTitle;

  @override
  List<String> get tags => _tags;

  @override
  String get sourceDisplayName => _sourceDisplayName;

  @override
  String? get localCoverPath => _localCoverPath;

  @override
  String? get fileSystemPath => _fileSystemPath;

  bool get localStorageExists => _localStorageExists;

  @override
  bool get canDelete => _canDelete;

  bool get hasMultipleEpisodes =>
      episodeFiles.length > 1 ||
      (!episodeFiles.containsKey(0) && episodeFiles.containsKey(1)) ||
      _eps.length > 1 ||
      _downloadedEps.length > 1;

  bool get isAlbum =>
      itemId.startsWith('local_album::') ||
      itemId.startsWith('local_archive::') ||
      sourceDisplayName == '图集';

  bool get isArchiveItem => itemId.startsWith('local_archive::');

  bool _archiveEncrypted = false;
  bool _archivePasswordMatched = false;
  ArchiveFormat _archiveFormat = ArchiveFormat.unknown;
  List<String>? _archiveChapterRealNames;

  bool get archiveEncrypted => _archiveEncrypted;
  bool get archivePasswordMatched => _archivePasswordMatched;
  ArchiveFormat get archiveFormat => _archiveFormat;

  bool get needsArchivePassword =>
      isArchiveItem && _archiveEncrypted && !_archivePasswordMatched;

  /// 未加密包也会标记为密码匹配，只有加密包的会话密码可供忘记。
  bool get canForgetArchivePassword =>
      isArchiveItem &&
      archiveEncrypted &&
      _fileSystemPath.isNotEmpty &&
      ArchivePasswordStore.instance.getSessionPassword(_fileSystemPath) != null;

  String get archiveFormatDisplay {
    final enc = _archiveEncrypted ? '加密 ' : '';
    switch (_archiveFormat) {
      case ArchiveFormat.cbz:
        return '${enc}CBZ';
      case ArchiveFormat.zip:
        return '${enc}ZIP';
      case ArchiveFormat.unknown:
        return '$enc压缩包';
    }
  }

  void markArchiveUnlocked(String password) {
    _archivePasswordMatched = true;
    ArchivePasswordStore.instance.setSessionPassword(
      _fileSystemPath,
      password,
    );
  }

  void markArchiveLocked() {
    _archivePasswordMatched = false;
    _localCoverPath = null;
  }

  bool get isManagedDownloadItem => itemId.startsWith('local_download::');

  @override
  Map<String, dynamic> toJson() => {
        'itemId': itemId,
        'originalId': originalId,
        'type': type.name,
        'name': name,
        'subTitle': subTitle,
        'tags': tags,
        'sourceDisplayName': sourceDisplayName,
        'fileSystemPath': fileSystemPath,
        'episodeFiles': {
          for (final entry in episodeFiles.entries)
            entry.key.toString(): entry.value,
        },
        'downloadedEps': downloadedEps,
        'eps': eps,
        'localCoverPath': localCoverPath,
        'localStorageExists': localStorageExists,
        'favoriteTarget': favoriteTarget,
        'sourceDbPath': sourceDbPath,
        'sourceDbId': sourceDbId,
        'sourceDirectory': sourceDirectory,
        'sourceDbRowId': sourceDbRowId,
        'sourceRowJson': sourceRowJson,
        'sourceRowTimeMillis': sourceRowTimeMillis,
        'comicSize': comicSize,
      };

  String _displayEpisodeTitle(String title) {
    if (_sourceDisplayName != '合集图集') {
      return title;
    }
    final itemTitle = _name.trim();
    final normalizedTitle = title.trim();
    if (itemTitle.isEmpty || !normalizedTitle.startsWith(itemTitle)) {
      return title;
    }
    final rest = normalizedTitle.substring(itemTitle.length).trimLeft();
    final cleaned =
        rest.replaceFirst(RegExp(r'^[\s/_\\\-—:：]+'), '').trimLeft();
    return cleaned.isEmpty ? title : cleaned;
  }

  @override
  Widget createReadingPage(
      {int? ep, int? page, ImageProvider<Object>? cachedCoverPreview}) {
    final data = createLocalReadingData(cachedCoverPreview: cachedCoverPreview);
    return ComicReadingPage(data, page ?? 1, ep ?? (data.hasEp ? 1 : 0));
  }

  LocalPathReadingData createLocalReadingData(
      {ImageProvider<Object>? cachedCoverPreview}) {
    final hasEp = hasMultipleEpisodes;
    final epsMap = hasEp
        ? {
            for (int i = 0; i < _eps.length; i++)
              '${i + 1}': _displayEpisodeTitle(_eps[i]),
          }
        : null;
    final data = LocalPathReadingData(
      title: name,
      id: localCoverReferenceForItem(this),
      downloadId: id,
      sourceKey: _sourceKeyForDownloadType(type),
      directoryPath: fileSystemPath ?? '',
      hasEp: hasEp,
      comicType: comicTypeForDownloadType(type),
      eps: epsMap,
      favoriteType: _favoriteTypeForDownloadType(type),
      tagSource: _sourceKeyForDownloadType(type),
      tagComicId: originalId.isEmpty ? itemId : originalId,
      tagFlatTags: tags,
      episodeFiles: episodeFiles,
      // 多章压缩包的文件键从 1 开始，阅读器角标和 checkEpDownloaded
      // 接收从 0 开始的位置。只换算阅读器副本，保留读取和导出的原键。
      downloadedEpisodeIndexes: isArchiveItem && hasEp && !downloadedEps.contains(0)
          ? downloadedEps.map((key) => key - 1)
          : downloadedEps,
      supportsImageSort: isAlbum && !isArchiveItem,
      archiveChapterRealNames: isArchiveItem ? _archiveChapterRealNames : null,
      cachedPreviewLoader: cachedCoverPreview == null
          ? null
          : (original) => LocalLibraryManager.instance
              .cloneIllustReaderPreview(this, cachedCoverPreview, original),
    );
    return data;
  }
}

class LocalPathReadingData extends ReadingData {
  LocalPathReadingData({
    required this.title,
    required this.id,
    required this.downloadId,
    required this.sourceKey,
    required this.directoryPath,
    required this.hasEp,
    required this.comicType,
    this.eps,
    this.favoriteType = const FavoriteType(0),
    this.tagSource,
    this.tagComicId,
    this.tagFlatTags = const <String>[],
    this.tagCategorizedTags = const <String, List<String>>{},
    required Map<int, List<String>> episodeFiles,
    required Iterable<int> downloadedEpisodeIndexes,
    this.supportsImageSort = false,
    this.archiveChapterRealNames,
    this.cachedPreviewLoader,
  }) : _episodeFiles = {
          for (final entry in episodeFiles.entries)
            entry.key: List<String>.from(entry.value),
        } {
    downloadedEps = List<int>.from(downloadedEpisodeIndexes);
  }

  final Map<int, List<String>> _episodeFiles;

  final String directoryPath;

  final bool supportsImageSort;

  final List<String>? archiveChapterRealNames;

  final Future<ui.Image?> Function(ReaderResolvedOriginal)? cachedPreviewLoader;

  @override
  Future<ui.Image?> loadCachedPreview(
      int ep, int page, String url, ReaderResolvedOriginal original) async {
    final loader = cachedPreviewLoader;
    final key = hasEp ? ep : 0;
    final files = _episodeFiles[key];
    final identity = original.source.identity;
    if (loader == null ||
        hasEp ||
        ep != 0 ||
        page != 0 ||
        files == null ||
        files.length != 1 ||
        isArchiveUri(url) ||
        original.source is! FileReaderPageSource ||
        !original.source.isAuthoritativeOriginal ||
        original.source.isPreviewOnly ||
        identity.workId != id ||
        identity.episode != ep ||
        identity.page != page ||
        !_sameLocalReaderPath(files.single, url) ||
        !_sameLocalReaderPath(url, original.file.path)) {
      return null;
    }
    await original.verifyCurrent();
    return loader(original);
  }

  @override
  String epDisplayName(int index) {
    final defaultNames =
        eps?.values.toList(growable: false) ?? const <String>[];
    return LocalLibraryManager.buildArchiveChapterDisplayName(
      index: index,
      defaultNames: defaultNames,
      realNames: archiveChapterRealNames,
    );
  }

  @override
  bool get supportsLocalImageSort => supportsImageSort;

  @override
  String get localImageSortMode =>
      LocalLibraryManager.instance.localAlbumImageSort;

  @override
  Future<void> setLocalImageSortMode(String value) async {
    appdata.settings[localAlbumImageSortSettingIndex] =
        normalizeLocalAlbumImageSort(value);
    await appdata.updateSettings();
  }

  @override
  final String title;

  @override
  final String id;

  @override
  final String downloadId;

  @override
  final String sourceKey;

  @override
  String? get untranslatedTagSource {
    final normalized = tagSource?.trim().toLowerCase() ?? '';
    return normalized == 'ehentai' || normalized == 'nhentai'
        ? normalized
        : null;
  }

  @override
  String get untranslatedTagComicId =>
      tagComicId?.trim().isNotEmpty == true ? tagComicId!.trim() : id;

  @override
  Iterable<String> get untranslatedTagFlatTags => tagFlatTags;

  @override
  Map<String, List<String>> get untranslatedTagCategorizedTags =>
      tagCategorizedTags;

  @override
  final bool hasEp;

  @override
  final Map<String, String>? eps;

  final String? tagSource;
  final String? tagComicId;
  final List<String> tagFlatTags;
  final Map<String, List<String>> tagCategorizedTags;

  @override
  final FavoriteType favoriteType;

  @override
  final ComicType comicType;

  @override
  bool get downloaded => false;

  @override
  Future<List<String>> loadEp(int ep) async {
    final key = hasEp ? ep : 0;
    if (!_episodeFiles.containsKey(key) && directoryPath.isNotEmpty) {
      _episodeFiles[key] = await _buildDownloadedEpisodeFilesForEp(
        directoryPath,
        key,
      );
    }
    final files = List<String>.from(_episodeFiles[key] ?? const <String>[]);
    if (!supportsImageSort) {
      return files;
    }
    return await _sortImagePathsAsync(
      files,
      sortMode: localImageSortMode,
    );
  }

  @override
  Stream<List<int>> loadImage(int ep, int page, String url) async* {
    if (isArchiveUri(url)) {
      final bytes =
          await ArchiveReadingService.instance.readEntryBytesByUri(url);
      yield bytes;
      return;
    }
    final bytes = await _readFileBytes(url);
    yield bytes ?? const <int>[];
  }

  @override
  ImageProvider createImageProvider(
    int ep,
    int page,
    String url, {
    StreamImageAbortSignal? abortSignal,
  }) {
    if (isArchiveUri(url)) {
      final parsed = parseArchiveUri(url)!;
      final fp = ArchiveReadingService.instance
          .fingerprintCachedFor(parsed.archivePath);
      final fileSize = fp?.fileSize ?? 0;
      final mtimeMillis = fp?.mtimeMillis ?? 0;
      return ArchiveImageProvider(
        archivePath: parsed.archivePath,
        entryPath: parsed.entryPath,
        fileSize: fileSize,
        mtimeMillis: mtimeMillis,
      );
    }
    return LocalLibraryManager.instance.imageProviderForLocalPath(url);
  }

  @override
  String buildImageKey(int ep, int page, String url) {
    if (isArchiveUri(url)) {
      final parsed = parseArchiveUri(url)!;
      final fp = ArchiveReadingService.instance
          .fingerprintCachedFor(parsed.archivePath);
      final fileSize = fp?.fileSize ?? 0;
      final mtimeMillis = fp?.mtimeMillis ?? 0;
      return 'archive::${fileSize}_$mtimeMillis::${parsed.archivePath}::${parsed.entryPath}';
    }
    return url;
  }

  @override
  Future<List<String>> loadEpNetwork(int ep) async {
    return loadEp(ep);
  }

  @override
  Stream<List<int>> loadImageNetwork(int ep, int page, String url) async* {
    yield* loadImage(ep, page, url);
  }
}

bool readArchiveUseChapterNumber() =>
    appdata.settings[archiveUseChapterNumberSettingIndex] == '1';

bool _sameLocalReaderPath(String left, String right) {
  String normalized(String value) {
    final path = p.normalize(p.absolute(value));
    return Platform.isWindows ? path.toLowerCase() : path;
  }

  return normalized(left) == normalized(right);
}

Future<void> writeArchiveUseChapterNumber(bool value) async {
  appdata.settings[archiveUseChapterNumberSettingIndex] = value ? '1' : '0';
  await appdata.updateSettings();
}

class LocalLibraryManager {
  static final LocalLibraryManager instance = LocalLibraryManager._();

  /// 持久化标记：source cache 的 coverPath 存此值表示"已探测、确认无可用封面"。
  /// 下次加载读到此值即跳过解析，直接渲染占位图标，不走 root 特权通道。
  /// 只有显式刷新/重扫时清除（reload 重建 cache 或手动 invalidate）。
  static const String noCoverSentinel = '__no_cover__';

  factory LocalLibraryManager() => instance;

  LocalLibraryManager._();

  bool _loaded = false;
  Object? _catalogScanVersion;
  Future<(Object, StackTrace)?>? _refreshTask;
  int _databaseSnapshotSequence = 0;
  final Map<String, Future<String?>> _coverResolutions = {};
  final Map<String, _CoverStage> _coverStages = {};
  int _coverSession = 0;
  final Map<String, String> _preparedSourceVersions = {};

  void _queueChangedCovers(Iterable<LocalLibraryComicItem> items) {
    var added = 0;
    final alive = <String>{};
    for (final item in items) {
      alive.add(item.id);
      final path = item.localCoverPath;
      if (path == null || path.isEmpty || path == noCoverSentinel) continue;
      final version =
          '${item.fileSystemPath}|${item.sourceRowTimeMillis}|${item._coverSourceFingerprint}';
      if (_preparedSourceVersions[item.id] == version) continue;
      _preparedSourceVersions[item.id] = version;
      if (++added <= 12) ImageBackgroundNotifications.committed(path);
    }
    _preparedSourceVersions.removeWhere((id, _) => !alive.contains(id));
  }

  /// A new page/permission session may retry failed reads without discarding
  /// successfully cached covers or touching any downloaded content.
  Future<void> beginIllustCoverSession() async {
    _coverSession++;
    await LocalCoverCache.clearNegatives();
  }

  Future<List<LocalLibraryComicItem>>? _managedDownloadsLoadTask;
  Future<void>? _coverOwnerSynchronization;
  List<LocalLibraryComicItem>? _managedDownloadsSnapshot;
  String? _managedDownloadsVersion;
  int _managedDownloadsGeneration = 0;
  final List<LocalLibraryComicItem> _items = [];
  final List<LocalLibraryStorageEntry> _storageEntries = [];
  final Map<String, LocalLibraryComicItem> _idIndex = {};
  final Map<String, LocalLibraryComicItem> _aliasIndex = {};
  final Map<String, List<LocalLibraryComicItem>> _coverCandidateIndex = {};

  Future<String> resolveCurrentDownloadPath() async {
    return resolvedDownloadRoot(configured: appdata.settings[22]);
  }

  Future<bool> shouldUseShizukuFallbackForCurrentDownloads() async {
    final currentPath = await resolveCurrentDownloadPath();
    final enabled = await _shouldUsePrivilegedFallbackForDirectory(currentPath);
    print(
      '[PicaKeep][Privileged] current downloads path=$currentPath fallback=$enabled',
    );
    return enabled;
  }

  Future<bool> shouldBypassDirectDownloadManagerForCurrentDownloads() async {
    final mode = normalizeManagedDataSourceMode(
      appdata.settings[managedDataSourceModeSettingIndex],
    );
    if (mode == managedDataSourceModeOriginalOnly) {
      return false;
    }
    return shouldUseShizukuFallbackForCurrentDownloads();
  }

  Future<bool> shouldUseDirectCurrentDownloadManager() async {
    final mode = normalizeManagedDataSourceMode(
      appdata.settings[managedDataSourceModeSettingIndex],
    );
    if (mode == managedDataSourceModeOriginalOnly) {
      return false;
    }
    return !await shouldUseShizukuFallbackForCurrentDownloads();
  }

  Future<bool> shouldUsePrivilegedManagedDownloadHandling() async {
    final sources = await _buildSources();
    for (final source in sources) {
      if (!source.isManagedDownload) {
        continue;
      }
      if (await _shouldUsePrivilegedFallbackForDirectory(source.path)) {
        return true;
      }
    }
    return false;
  }

  Future<ManagedSourceAccessRequirement> getManagedSourceAccessRequirement(
      String mode,
      {bool refreshAccess = false}) async {
    final normalizedMode = normalizeManagedDataSourceMode(mode);
    final currentPath = await resolveCurrentDownloadPath();
    final originalPath = configuredOriginalDownloadPath;
    final paths = <String>[
      switch (normalizedMode) {
        managedDataSourceModeCurrentOnly => currentPath,
        managedDataSourceModeOriginalOnly => originalPath ?? '',
        managedDataSourceModeCurrentAndOriginal => currentPath,
        _ => currentPath,
      },
      if (normalizedMode == managedDataSourceModeCurrentAndOriginal &&
          originalPath != null &&
          originalPath.isNotEmpty &&
          originalPath != currentPath)
        originalPath,
    ].map((e) => e.trim()).where((e) => e.isNotEmpty).toSet().toList();

    if (paths.isEmpty) {
      return ManagedSourceAccessRequirement.ok;
    }

    final rootEnabled = normalizeAndroidRootMode(
            appdata.settings[androidRootModeSettingIndex]) ==
        '1';
    final shizukuEnabled = normalizeAndroidShizukuMode(
          appdata.settings[androidShizukuModeSettingIndex],
        ) ==
        '1';
    final rootGranted =
        rootEnabled ? await _hasRootAccess(forceRefresh: refreshAccess) : false;
    final shizukuGranted = shizukuEnabled
        ? await _hasShizukuPermission(forceRefresh: refreshAccess)
        : false;

    for (final path in paths) {
      if (_canAccessDirectoryWithDartIo(path)) {
        continue;
      }
      if (!Platform.isAndroid) {
        continue;
      }
      if (rootGranted) {
        continue;
      }
      if (!shizukuEnabled || !shizukuGranted) {
        return ManagedSourceAccessRequirement.shizukuPermissionMissing;
      }
      if (await _existsWithShizukuAccess(path)) {
        continue;
      }
      if (_looksLikeRootOnlyPath(path)) {
        return ManagedSourceAccessRequirement.rootRequired;
      }
      return ManagedSourceAccessRequirement.shizukuPermissionMissing;
    }

    return ManagedSourceAccessRequirement.ok;
  }

  Future<List<LocalLibraryComicItem>>
      getCurrentDownloadsWithShizukuFallback() async {
    final source = await _currentDownloadSource();
    if (!await _directoryExists(source.path)) {
      print(
        '[PicaKeep][Privileged] current downloads source missing: ${source.path}',
      );
      return const <LocalLibraryComicItem>[];
    }
    final items = await _loadManagedDownloadSourceMetadata(
      source,
      trustStorageFromDatabase: true,
    );
    print(
      '[PicaKeep][Privileged] current downloads loaded ${items.length} items from ${source.path}',
    );
    _sortItems(items, localLibraryListSort);
    return items;
  }

  Future<int> refreshCurrentDownloadsWithShizukuFallback() async {
    return (await getCurrentDownloadsWithShizukuFallback()).length;
  }

  Future<Directory> _localCacheRoot() async {
    final support = await getApplicationSupportDirectory();
    return Directory(_joinPath(support.path, 'local_library_cache'));
  }

  Future<LocalLibrarySource> _currentDownloadSource() async {
    return LocalLibrarySource(
      id: 'current_download',
      title: '本应用下载目录',
      path: await resolveCurrentDownloadPath(),
      kind: LocalLibrarySourceKind.currentDownload,
    );
  }

  /// 主动重扫时清除各来源遗留的“无封面”标记，允许重新发现后来补齐的文件。
  /// 新解析失败只进入短期负缓存，不再将权限故障持久化为永久缺失。
  Future<int> clearAllNoCoverSentinels() async {
    var cleared = 0;
    for (final source in await _buildSources()) {
      if (_pixivMergeProtectsLocalPath(source.path)) continue;
      final cache = await _loadSourceCache(source);
      if (cache.clearNoCoverSentinels()) {
        await cache.save();
        cleared++;
      }
    }
    return cleared;
  }

  Future<_LocalLibrarySourceCache> _loadSourceCache(
    LocalLibrarySource source,
  ) async {
    final root = await _localCacheRoot();
    final file =
        File(_joinPath(root.path, '${_safeCacheName(source.id)}.json'));
    if (!file.existsSync()) {
      return _LocalLibrarySourceCache(
          file, <String, _LocalLibraryCachedItem>{});
    }
    try {
      final data =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      if (data['version'] != _LocalLibrarySourceCache.version) {
        return _LocalLibrarySourceCache(
            file, <String, _LocalLibraryCachedItem>{});
      }
      final rawItems = data['items'];
      final items = <String, _LocalLibraryCachedItem>{};
      if (rawItems is Map) {
        for (final entry in rawItems.entries) {
          final value = entry.value;
          if (value is Map) {
            items[entry.key.toString()] = _LocalLibraryCachedItem.fromJson(
              Map<String, dynamic>.from(value),
            );
          }
        }
      }
      return _LocalLibrarySourceCache(file, items);
    } catch (_) {
      return _LocalLibrarySourceCache(
          file, <String, _LocalLibraryCachedItem>{});
    }
  }

  Future<File> _writeDatabaseSnapshot(
    LocalLibrarySource source,
    Uint8List dbBytes,
  ) async {
    // 冻结期不写源/目标根的扫描快照（调用方也已在屏障外等待/跳过）。
    if (!_pixivMergeAllowsInFlightReader(source.path)) {
      _ensurePixivMergeLocalWriteAllowed(source.path, '_writeDatabaseSnapshot');
    }
    final root = await _localCacheRoot();
    final dbDir = Directory(_joinPath(root.path, 'db'));
    await dbDir.create(recursive: true);
    final file = File(_joinPath(dbDir.path,
        '${_safeCacheName(source.id)}_${_databaseSnapshotSequence++}.db'));
    await file.writeAsBytes(dbBytes, flush: true);
    return file;
  }

  Future<String?> _resolveNamedCoverPath(String dirPath) async {
    for (final candidate in const [
      'cover.jpg',
      'cover.jpeg',
      'cover.png',
      'cover.webp',
    ]) {
      final path = _joinPath(dirPath, candidate);
      if (await _fileExists(path)) {
        return path;
      }
    }
    return null;
  }

  Future<LocalLibraryRestoredFileMetadata> buildRestoredFileMetadata(
    String itemDirectory,
  ) async {
    final episodeFiles =
        await _buildDownloadedEpisodeFiles(itemDirectory, null);
    final orderedEpisodes = episodeFiles.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final coverPath = await _pickCoverPath(
      itemDirectory,
      orderedEpisodes.isEmpty ? const <String>[] : orderedEpisodes.first.value,
    );
    final sizeMb = await _computeDirectorySizeMbForPath(itemDirectory);
    return LocalLibraryRestoredFileMetadata(
      episodeFiles: episodeFiles,
      coverPath: coverPath,
      sizeMb: sizeMb,
      downloadedEps: List<int>.from(orderedEpisodes.map((entry) => entry.key)),
      eps: _buildLocalEpisodeNames(episodeFiles.length),
    );
  }

  Future<void> persistRestoredFileMetadataCache({
    required String sourceDbPath,
    required String sourceDbId,
    required String itemDirectory,
    required LocalLibraryRestoredFileMetadata metadata,
  }) async {
    final normalizedDbPath = sourceDbPath.trim();
    final normalizedId = sourceDbId.trim();
    final normalizedDirectory = itemDirectory;
    if (normalizedDbPath.isEmpty ||
        normalizedId.isEmpty ||
        normalizedDirectory.isEmpty) {
      return;
    }

    final normalizedTargetDbPath =
        normalizedDbPath.replaceAll('\\', '/').toLowerCase();
    LocalLibrarySource? source;
    for (final candidate in await _buildSources()) {
      if (!candidate.isManagedDownload) {
        continue;
      }
      final candidateDbPath = _joinPath(candidate.path, 'download.db')
          .replaceAll('\\', '/')
          .toLowerCase();
      if (candidateDbPath == normalizedTargetDbPath) {
        source = candidate;
        break;
      }
    }
    if (source == null) {
      return;
    }
    if (_pixivMergeProtectsLocalPath(source.path)) return;

    final cache = await _loadSourceCache(source);
    cache.setItem(
      normalizedId,
      normalizedDirectory,
      _LocalLibraryCachedItem(
        coverPath: metadata.coverPath,
        episodeFiles: metadata.episodeFiles,
      ),
    );
    await cache.save();
  }

  /// 普通可读的下载封面直接使用原文件；只有无法直读时才保留应用内副本。
  /// 旧副本仍可作为权限暂不可用时的回退，不在来源切换时删除。
  Future<String?> _resolveManagedDownloadCover(
    LocalLibraryComicItem item, {
    bool Function()? canContinue,
  }) async {
    final isCurrent = canContinue ?? () => true;
    if (!isCurrent()) return null;
    final entryKey = _coverCacheEntryKey(item);
    final sourceFingerprint = item._coverSourceFingerprint ??
        await LocalCoverCache.fingerprintForAsync(File(item.fileSystemPath!));
    final sourcePath = await IllustCoverDiagnostics.measure(
        'source.resolve', () => _resolveManagedDownloadSourceCoverPath(item));
    if (!isCurrent()) return null;
    if (sourcePath != null && sourcePath.isNotEmpty) {
      // 压缩包已提取到应用内的封面也直接复用，避免再复制一份原图。
      final readability = _isUnifiedLocalCoverPath(sourcePath)
          ? _CoverSourceReadability.readable
          : await IllustCoverDiagnostics.measure('source.readability',
              () => _probeCoverSource(sourcePath, isCurrent));
      if (!isCurrent() || readability == _CoverSourceReadability.obsolete) {
        return null;
      }
      if (readability == _CoverSourceReadability.readable) {
        await _persistManagedDownloadCoverPath(item, sourcePath);
        IllustCoverDiagnostics.event('source.direct');
        return isCurrent() ? sourcePath : null;
      }
    }
    final known =
        await LocalCoverCache.lookup(entryKey, fingerprint: sourceFingerprint);
    if (!isCurrent()) return null;
    if (known != null && _isUnifiedLocalCoverPath(known)) return known;
    if (await LocalCoverCache.isKnownMissing(entryKey,
        fingerprint: sourceFingerprint)) {
      return null;
    }
    if (sourcePath == null || sourcePath.isEmpty) {
      // Storage helpers collapse permission errors and empty listings to null.
      // This is not proof of absence: keep only a short retryable failure.
      await LocalCoverCache.markMissing(entryKey,
          fingerprint: sourceFingerprint, transient: true);
      return null;
    }
    final stored = await _stageCover(sourcePath, entryKey, isCurrent,
        cacheFingerprint: sourceFingerprint);
    if (!isCurrent()) return null;
    if (stored == null || stored.isEmpty) {
      await LocalCoverCache.markMissing(entryKey,
          fingerprint: sourceFingerprint, transient: true);
      return null;
    }
    await IllustCoverDiagnostics.measure(
        'source.persist', () => _persistManagedDownloadCoverPath(item, stored));
    return isCurrent() ? stored : null;
  }

  bool _isUnifiedLocalCoverPath(String path) {
    final normalized = path.trim().replaceAll('\\', '/').toLowerCase();
    if (normalized.isEmpty || normalized == noCoverSentinel) {
      return false;
    }
    final root = LocalCoverCache.rootDirectory()
        .path
        .replaceAll('\\', '/')
        .toLowerCase();
    return normalized == root || normalized.startsWith('$root/');
  }

  /// 兼容旧内部副本的定位键；暂保留来源和路径，避免不同下载根相互覆盖。
  /// 新生命周期的作品身份不应直接采用此旧键。
  String _coverCacheEntryKey(LocalLibraryComicItem item) {
    return LocalCoverCache.entryKeyFor(
      sourceId: _managedDownloadSourceIdForItem(item) ?? 'unknown',
      originalId: item.originalId,
      sourceRelative: item.fileSystemPath ?? '',
    );
  }

  // plan/12：原 `_isManagedDownloadCoverCachePath` 已删除。
  //
  // 它用"路径前缀是否在 managed_download_covers 下"判断缓存是否可用 ——
  // 封面缓存统一到 `App.dataPath/local_library_cache/covers` 之后这个判据
  // 必然为假，会把**所有**缓存判成不可用（于是每次进页面重解一遍）。
  // 判据已回归本质：文件在且非空即可用，由 LocalCoverCache.lookup 核验。

  Future<void> _persistManagedDownloadCoverPath(
    LocalLibraryComicItem item,
    String coverPath,
  ) async {
    if (_pixivMergeProtectsLocalPath(item.fileSystemPath ?? '')) return;
    // 调用方已重新核实来源可读；同路径无需为每张新卡读解整份来源索引。
    // 强制刷新会重读元数据并创建新条目，换路径及新来源仍走下方读写。
    // 不能比较会被解析回写的 localCoverPath，否则保存失败后无法再次补写。
    if (item._sourceCachedCoverPath == coverPath) return;
    final sourceId = _managedDownloadSourceIdForItem(item);
    if (sourceId == null) {
      return;
    }
    final cache = await _loadSourceCache(
      LocalLibrarySource(
        id: sourceId,
        title: '',
        path: '',
        kind: sourceId == 'original_download'
            ? LocalLibrarySourceKind.originalDownload
            : LocalLibrarySourceKind.currentDownload,
      ),
    );
    final dirPath = item.fileSystemPath ?? '';
    if (dirPath.isEmpty) {
      return;
    }
    final existing = cache.itemFor(item.originalId, dirPath);
    if (existing?.coverPath == coverPath) return;
    cache.setItem(
      item.originalId,
      dirPath,
      _LocalLibraryCachedItem(
        coverPath: coverPath,
        episodeFiles: existing?.episodeFiles ?? item.episodeFiles,
      ),
    );
    await cache.save();
  }

  String? _managedDownloadSourceIdForItem(LocalLibraryComicItem item) {
    const prefix = 'local_download::';
    final id = item.id;
    if (!id.startsWith(prefix)) {
      return null;
    }
    final remaining = id.substring(prefix.length);
    final separatorIndex = remaining.lastIndexOf('::');
    if (separatorIndex <= 0) {
      return null;
    }
    return remaining.substring(0, separatorIndex);
  }

  Future<String?> _resolveManagedDownloadSourceCoverPath(
    LocalLibraryComicItem item,
  ) async {
    final dirPath = item.fileSystemPath ?? '';
    if (dirPath.isEmpty || !item.localStorageExists) {
      return null;
    }
    // 产物是**压缩包文件**（Pixiv 打包开关 `settings[148]`）时，封面在包里面：
    // `cover.jpg` 是打包时写进去的第一个条目（与目录形态的产物一致），
    // 下面那套"在目录下找 cover.*"与"列页取第一张"都拿不到它。
    //
    // 提取成真实文件后直接复用；调用方需要可读路径，不能返回 archive:// URI。
    if (isArchivePath(dirPath)) {
      try {
        final index = await IllustCoverDiagnostics.measure('archive.index',
            () => ArchiveReadingService.instance.getIndex(dirPath));
        final coverEntry = pickArchiveCoverEntry(index);
        if (coverEntry == null) {
          return null;
        }
        return await IllustCoverDiagnostics.measure(
            'archive.extract',
            () => ArchiveReadingService.instance
                .extractCoverToCache(dirPath, coverEntry));
      } catch (_) {
        // 包损坏 / 无权限：按"没有封面"处理，不让列表整体报错。
        return null;
      }
    }
    // A single-image Pixiv artifact is already the cover. Check its real file
    // type before probing impossible children such as image.png/cover.jpg;
    // each missing child is redundant IO (and a separate privileged lookup
    // when Root/Shizuku access is enabled).
    // The shared helper deliberately rejects directories named *.png/*.jpg.
    if (_isVisibleImagePath(dirPath)) {
      final fileArtifact = await _buildFileArtifactEpisodeFiles(dirPath, 0);
      if (fileArtifact != null && fileArtifact.isNotEmpty) {
        return fileArtifact.first;
      }
      // The direct type probe can fail under scoped storage. The privileged
      // stat contract also accepts regular files only, never a same-name dir.
      if (await PrivilegedStorageAccess.fileStat(dirPath) != null) {
        return dirPath;
      }
    }
    for (final candidate in const [
      'cover.jpg',
      'cover.jpeg',
      'cover.png',
      'cover.webp',
    ]) {
      final path = _joinPath(dirPath, candidate);
      if (await _fileExists(path)) {
        return path;
      }
    }
    final ep = item.hasMultipleEpisodes ? 1 : 0;
    final files = await _buildDownloadedEpisodeFilesForEp(dirPath, ep);
    if (files.isEmpty) {
      return null;
    }
    return files.first;
  }

  // plan/12：原 `_managedDownloadCoverCacheFile` / `_managedDownloadCoverCacheKey`
  // / `_stableHash` 已删除 —— 缓存文件的命名与原子写入统一由 `LocalCoverCache`
  // 负责（它用三段式条目键 + 稳定哈希，且扩展名只允许已知图片格式）。
  // 这里保留 `_coverCacheExtensionForPath`：调用方要把来源扩展名**告诉**
  // `LocalCoverCache.storeBytes`，避免它退化成 `.img`。

  String _coverCacheExtensionForPath(String path) {
    final lower = _basename(path).toLowerCase();
    for (final ext in const ['.jpg', '.jpeg', '.png', '.webp']) {
      if (lower.endsWith(ext)) {
        return ext;
      }
    }
    return '.img';
  }

  /// 为本地漫画项返回封面 provider，与「异步预解析时序」解耦。
  ///
  /// 退出再进列表时，item 的 localCoverPath 可能尚未被 _prefetchLocalCovers 回写
  /// （首帧为 null），若此时 provider 取空就会出现「有时不显示封面」。这里改为
  /// 惰性 provider：localCoverPath 已有值时直接用；为空时返回一个 StreamImageProvider，
  /// 其 loader 内部先 resolveCoverPathForItem（含目录扫描兜底、走特权通道、并回写
  /// item._localCoverPath）再读字节——封面由 provider 自拉，不再依赖外部 setState 时序。
  /// key 用稳定的 item.id，imageCache 跨进出页面命中，避免重复解析与闪烁。
  ImageProvider<Object>? coverImageProviderForItem(LocalLibraryComicItem item) {
    if (!item.localStorageExists) {
      return null;
    }
    final cached = item.localCoverPath?.trim();
    if (!item.isManagedDownloadItem &&
        cached != null &&
        cached.isNotEmpty &&
        cached != noCoverSentinel) {
      // Preserve the ordinary-access file-buffer fast path for album grids.
      // The factory performs no synchronous existence/stat probes.
      return imageProviderForLocalPath(cached);
    }
    return StreamImageProvider(
      () async {
        final resolved = await resolveCoverPathForItem(item);
        if (resolved == null || resolved.isEmpty) {
          return Stream<List<int>>.value(const <int>[]);
        }
        final bytes = await _readFileBytes(resolved);
        return Stream<List<int>>.value(bytes ?? const <int>[]);
      },
      'local_cover::${App.dataPath}::${item.id}::${item.fileSystemPath}::'
      '${item._coverSourceFingerprint ?? item.sourceRowTimeMillis}::'
      '$_managedDownloadsGeneration::'
      '${App.localDataVersion.value}::${App.serviceConfigVersion.value}::'
      '${App.serviceRuntimeVersion.value}',
    );
  }

  /// Called only by the page's bounded idle queue, never by an item builder.
  Future<ImageProvider<Object>?> prepareIllustCover(
      LocalLibraryComicItem item, int width,
      {required bool Function() canContinue}) async {
    if (!canContinue()) return null;
    final cover = await IllustCoverDiagnostics.measure(
        'source.total', () => _resolveIllustCoverSource(item, canContinue));
    if (cover == null || !canContinue()) return null;
    Future<void> Function(String path)? onPublished;
    Future<void> Function(String path, Future<void> Function() publish)?
        onPublish;
    var quotaExempt = false;
    try {
      final identity = downloadedCoverIdentity(item);
      if (identity != null) {
        await registerLocalCoverSource(identity, item.fileSystemPath!, cover);
        onPublished = await CoverCache.instance.prepareLocalDerivative(identity,
            sourceId: localCoverSourceId(identity, item.fileSystemPath!));
        onPublish = await CoverCache.instance.prepareLocalDerivativePublisher(
            identity,
            sourceId: localCoverSourceId(identity, item.fileSystemPath!));
        quotaExempt = await localCoverHasLocalOwner(identity);
      }
    } catch (error) {
      LogManager.addLog(LogLevel.warning, 'CoverLifecycle',
          '插画封面来源登记失败：${error.runtimeType}');
    }
    if (!canContinue()) return null;
    final preparedProvider = await CoverThumbnailCache.prepareProvider(
        cover, width,
        onPublished: onPublished,
        onPublish: onPublish,
        quotaExempt: quotaExempt,
        canContinue: canContinue,
        trace: IllustCoverDiagnostics.enabled ? CoverThumbnailTrace() : null);
    if (!canContinue()) return null;
    IllustCoverDiagnostics.event('provider.ready');
    // Ordinary readable originals use the same bounded file-buffer decoder as
    // cached sources. Privileged storage still stages through its read helper.
    // Failed decode admission must not restart an unrestricted original codec.
    return preparedProvider;
  }

  Future<ui.Image?> cloneIllustReaderPreview(LocalLibraryComicItem item,
      ImageProvider<Object> provider, ReaderResolvedOriginal original) async {
    final artifact = item.fileSystemPath;
    if (item.isArchiveItem ||
        item.hasMultipleEpisodes ||
        artifact == null ||
        !_sameLocalReaderPath(artifact, original.file.path)) {
      return null;
    }
    await original.verifyCurrent();
    final direct = await CoverThumbnailCache.cloneCachedReaderPreview(provider,
        original: original.file,
        snapshot: original.fileSnapshot,
        originalSize: original.metadata.size);
    if (direct != null) return direct;
    final fingerprint = '${original.file.path}|${original.fileSnapshot.size}|'
        '${original.fileSnapshot.modified.millisecondsSinceEpoch}';
    for (final key in <String>[
      _coverCacheEntryKey(item),
      _illustCoverStageEntryKey(item, original.file.path),
    ]) {
      final alias = await LocalCoverCache.lookup(key, fingerprint: fingerprint);
      if (alias == null || !_isUnifiedLocalCoverPath(alias)) continue;
      final cached = await CoverThumbnailCache.cloneCachedReaderPreview(
          provider,
          original: original.file,
          snapshot: original.fileSnapshot,
          originalSize: original.metadata.size,
          validatedAliasPath: alias);
      if (cached != null) return cached;
    }
    return null;
  }

  /// 普通来源直接交给受限解码器；确实无法读取时才通过特权通道中转。
  Future<String?> _resolveIllustCoverSource(
      LocalLibraryComicItem item, bool Function() canContinue) async {
    if (!canContinue() || !item.localStorageExists) return null;
    String? source;
    if (item.isManagedDownloadItem) {
      final artifact = item.fileSystemPath;
      if (artifact == null || artifact.isEmpty) return null;
      final fingerprint =
          await LocalCoverCache.fingerprintForAsync(File(artifact));
      if (!canContinue()) return null;
      item._coverSourceFingerprint = fingerprint;
      source =
          await _resolveManagedDownloadCover(item, canContinue: canContinue);
      if (source != null && canContinue()) item._localCoverPath = source;
      return source;
    } else {
      final cached = item.localCoverPath?.trim();
      if (cached != null &&
          cached.isNotEmpty &&
          cached != noCoverSentinel &&
          await _fileExists(cached)) {
        source = cached;
      } else {
        final artifact = item.fileSystemPath;
        if (artifact == null || artifact.isEmpty) return null;
        source = await _resolveNonManagedCoverPath(item, artifact);
        if (source != null) item._localCoverPath = source;
      }
      if (source != null && !_isUnifiedLocalCoverPath(source)) {
        final fingerprint =
            await LocalCoverCache.fingerprintForAsync(File(source));
        if (!canContinue()) return null;
        final known = await LocalCoverCache.lookup(
            _illustCoverStageEntryKey(item, source),
            fingerprint: fingerprint);
        if (!canContinue()) return null;
        // Keep the original metadata hint, even when borrowing its old copy.
        if (known != null) return known;
      }
    }
    if (source == null || source.isEmpty || !canContinue()) return null;
    if (_isUnifiedLocalCoverPath(source)) {
      // Archive materialization already owns a usable local file; do not copy
      // its uncompressed member into a second managed-cover cache entry.
      item._localCoverPath = source;
      return source;
    }
    if (!p.isAbsolute(source) || source.contains('://')) {
      return _resolveStagedIllustCoverSource(item, canContinue);
    }
    final readability = await IllustCoverDiagnostics.measure(
        'source.readability', () => _probeCoverSource(source!, canContinue));
    if (!canContinue() || readability == _CoverSourceReadability.obsolete) {
      return null;
    }
    if (readability == _CoverSourceReadability.inaccessible) {
      return _resolveStagedIllustCoverSource(item, canContinue);
    }
    // 非托管条目的原路径只作内存提示，缓存清理不能将它登记为可删除副本。
    item._localCoverPath = source;
    IllustCoverDiagnostics.event('source.direct');
    return source;
  }

  Future<String?> _resolveStagedIllustCoverSource(
      LocalLibraryComicItem item, bool Function() canContinue) async {
    final source = await resolveCoverPathForItem(item);
    if (source == null || !canContinue()) return null;
    if (_isUnifiedLocalCoverPath(source)) return source;
    return _stageCover(
        source, _illustCoverStageEntryKey(item, source), canContinue);
  }

  /// exists/stat 不能证明受限目录可读：只读取固定前缀，并在关闭句柄后核对版本。
  /// 来源中途变化时本次请求作废，不能转而复制新版本并回写旧请求。
  Future<_CoverSourceReadability> _probeCoverSource(
      String source, bool Function() canContinue) async {
    RandomAccessFile? opened;
    var readCompleted = false;
    try {
      final file = File(source);
      final before = await file.stat();
      if (!canContinue()) return _CoverSourceReadability.obsolete;
      if (before.type != FileSystemEntityType.file || before.size == 0) {
        return _CoverSourceReadability.inaccessible;
      }
      opened = await file.open();
      if (!canContinue()) return _CoverSourceReadability.obsolete;
      final prefix = await opened.read(32);
      readCompleted = true;
      await opened.close();
      opened = null;
      if (!canContinue() || prefix.isEmpty) {
        return _CoverSourceReadability.obsolete;
      }
      final after = await file.stat();
      if (!canContinue() ||
          after.type != FileSystemEntityType.file ||
          after.size != before.size ||
          after.modified != before.modified) {
        return _CoverSourceReadability.obsolete;
      }
      return _CoverSourceReadability.readable;
    } on FileSystemException {
      return canContinue() && !readCompleted
          ? _CoverSourceReadability.inaccessible
          : _CoverSourceReadability.obsolete;
    } finally {
      try {
        await opened?.close();
      } on FileSystemException {
        // The fallback handles inaccessible sources; no handle may escape.
      }
    }
  }

  String _illustCoverStageEntryKey(LocalLibraryComicItem item, String source) =>
      LocalCoverCache.entryKeyFor(
          sourceId: 'illust::${item.id}',
          originalId: item.originalId,
          sourceRelative: source);

  /// 漫画与插画共用中转任务；一个调用方离页不影响仍在等待的其他调用方。
  Future<String?> _stageCover(
      String source, String key, bool Function() canContinue,
      {String? cacheFingerprint}) async {
    if (!canContinue()) return null;
    // 冻结期跳过源/目标根的封面暂存（不写、不发布缓存）。
    if (_pixivMergeProtectsLocalPath(source)) return null;
    final sourceFingerprint =
        await LocalCoverCache.fingerprintForAsync(File(source));
    // 下载副本仍沿用产物版本；另行核对实际图片，不能只靠目录时间戳判断变化。
    final fingerprint = cacheFingerprint ?? sourceFingerprint;
    if (!canContinue()) return null;
    final taskKey = '${App.dataPath}::$key::$fingerprint::$sourceFingerprint';
    final active = _coverStages[taskKey];
    if (active != null) {
      active.consumers.add(canContinue);
      final result = await active.result;
      return canContinue() ? result : null;
    }
    final task = _CoverStage()..consumers.add(canContinue);
    task.result = () async {
      final known = await LocalCoverCache.lookup(key, fingerprint: fingerprint);
      if (known != null) return known;
      if (!task.canContinue) return null;
      final bytes = await IllustCoverDiagnostics.measure(
          'source.read', () => _readFileBytes(source));
      IllustCoverDiagnostics.event('source.bytes',
          arguments: {'bytes': bytes?.length ?? 0});
      if (bytes == null || bytes.isEmpty || !task.canContinue) return null;
      if (await LocalCoverCache.fingerprintForAsync(File(source)) !=
          sourceFingerprint) {
        return null;
      }
      if (!task.canContinue) return null;
      return LocalCoverCache.storeBytes(
          entryKey: key,
          bytes: bytes,
          fingerprint: fingerprint,
          extension: _coverCacheExtensionForPath(source));
    }();
    _coverStages[taskKey] = task;
    try {
      final result = await task.result;
      return canContinue() ? result : null;
    } finally {
      if (identical(_coverStages[taskKey], task)) {
        _coverStages.remove(taskKey);
      }
    }
  }

  ImageProvider<Object> imageProviderForLocalPath(String path) {
    // 关键：root/shizuku 模式下，对 /storage/emulated/0/... 外部路径，
    // File.existsSync() 会因挂载点可见而返回 true，但 FileImage 内部的
    // readAsBytes() 受 scoped storage 限制静默失败 → 破图。若此时按 existsSync
    // 走 FileImage 快路径，特权通道（StreamImageProvider → _readFileBytes）就
    // 永远不触发——这正是「封面没能用上 root/shizuku 权限」的根因。
    // 因此特权模式启用时一律走 StreamImageProvider：其 _readFileBytes 已是
    // dart:io 优先、读到空再回退特权通道（见第六轮修正），full-access / 应用
    // 沙箱内仍走 dart:io 命中，无回归；root/shizuku 下才真正落到特权通道。
    if (!_isAndroidPrivilegedAccessEnabled()) {
      return FileImage(File(path));
    }
    return StreamImageProvider(
      () async {
        final bytes = await _readFileBytes(path);
        return Stream<List<int>>.value(bytes ?? const <int>[]);
      },
      'local_file::$path',
    );
  }

  Future<String?> resolveCoverPathForItem(LocalLibraryComicItem item) async {
    final key =
        '${App.dataPath}::${item.id}::${item.fileSystemPath}::$_coverSession';
    final task = _coverResolutions.putIfAbsent(
        key,
        () => IllustCoverDiagnostics.measure('resolve', () async {
              item._coverSourceFingerprint =
                  await LocalCoverCache.fingerprintForAsync(
                      File(item.fileSystemPath!));
              return _resolveCoverPathForItem(item);
            }));
    try {
      final result = await task;
      if (result != null && result.isNotEmpty) {
        item._localCoverPath = result;
        try {
          final identity = downloadedCoverIdentity(item);
          if (identity != null) {
            await registerLocalCoverSource(
                identity, item.fileSystemPath!, result);
          }
        } catch (error) {
          LogManager.addLog(LogLevel.warning, 'CoverLifecycle',
              '本地封面来源登记失败：${error.runtimeType}');
        }
      }
      return result;
    } finally {
      if (identical(_coverResolutions[key], task)) {
        _coverResolutions.remove(key);
      }
    }
  }

  Future<String?> _resolveCoverPathForItem(LocalLibraryComicItem item) async {
    if (!item.localStorageExists) {
      return null;
    }
    final cached = item.localCoverPath?.trim();
    if (item.isManagedDownloadItem) {
      final managedCached = await _resolveManagedDownloadCover(item);
      if (managedCached != null && managedCached.isNotEmpty) {
        // `_prefetchIllustCovers` 会在后台完成解析后触发 setState；如果不把
        // 结果写回条目，重建出来的卡片仍会拿到同一个惰性 provider key，
        // Flutter 可能复用首次失败的 ImageCache 结果，表现为“缓存已经生成
        // 但插画页仍然是破图”。
        item._localCoverPath = managedCached;
        return managedCached;
      }
      // 解析器已探测同目录并记录短期失败；不在这里重复扫描。
      return null;
    } else if (cached != null &&
        cached.isNotEmpty &&
        cached != noCoverSentinel &&
        await _fileExists(cached)) {
      return cached;
    }
    final dirPath = item.fileSystemPath;
    if (dirPath == null || dirPath.isEmpty) {
      return null;
    }
    // 非 managed 项（图集 / 本地扫描）：目录扫描兜底解析封面。解析成功后
    // 回写 item._localCoverPath，使同步路径（详情页 resolveLocalComicCoverPath、
    // 图集页 _coverFile）下次能直接命中——否则那些项首帧 episodeFiles 可能为空、
    // localCoverPath 为 null，同步路径找不到封面而破图，只有本异步路径能扫出来。
    final resolved = await _resolveNonManagedCoverPath(item, dirPath);
    if (resolved != null && resolved.isNotEmpty) {
      item._localCoverPath = resolved;
    }
    return resolved;
  }

  Future<String?> _resolveNonManagedCoverPath(
    LocalLibraryComicItem item,
    String dirPath,
  ) async {
    final namedCover = await _resolveNamedCoverPath(dirPath);
    if (namedCover != null && namedCover.isNotEmpty) {
      return namedCover;
    }
    for (final files in item.episodeFiles.values) {
      if (files.isNotEmpty) {
        return files.first;
      }
    }
    final flatImages = await _sortedImageFilesForPath(
      dirPath,
      sortMode: localAlbumImageSortNameAsc,
    );
    if (flatImages.isNotEmpty) {
      return flatImages.first;
    }
    return null;
  }

  Future<List<_CollectionShellEpisode>>
      _buildCollectionShellEpisodesForFormalPath(
    String formalPath,
    String formalTitle,
  ) async {
    final episodes = <_CollectionShellEpisode>[];
    final directImages = await _sortedContentImagesForPath(formalPath);
    if (directImages.isNotEmpty) {
      episodes.add(
        _CollectionShellEpisode(
          title: formalTitle,
          files: directImages,
        ),
      );
    }

    final chapterEntries = (await _listDirectoryEntries(formalPath))
        .where((entry) => entry.isDirectory)
        .where((entry) => entry.name != _localTrashDirectoryName)
        .toList()
      ..sort((a, b) => _naturalCompare(a.name, b.name));
    for (final chapterEntry in chapterEntries) {
      final files =
          await _sortedRecursiveContentImagesForPath(chapterEntry.path);
      if (files.isEmpty) {
        continue;
      }
      episodes.add(
        _CollectionShellEpisode(
          title: _collectionShellEpisodeTitle(formalTitle, chapterEntry.name),
          files: files,
        ),
      );
    }
    return episodes;
  }

  Future<List<String>> _sortedContentImagesForPath(String dirPath) async {
    final files = await _sortedImageFilesForPath(
      dirPath,
      sortMode: localAlbumImageSortNameAsc,
    );
    return files.where((path) => !_isCoverLikePath(path)).toList();
  }

  Future<List<String>> _sortedRecursiveContentImagesForPath(
    String dirPath,
  ) async {
    final files = <String>[];
    await _collectRecursiveImageFiles(dirPath, files);
    files.sort((a, b) => _compareImagePaths(a, b, localAlbumImageSortNameAsc));
    return files.where((path) => !_isCoverLikePath(path)).toList();
  }

  Future<void> _collectRecursiveImageFiles(
    String dirPath,
    List<String> sink,
  ) async {
    final entries = await _listDirectoryEntries(dirPath);
    for (final entry in entries) {
      if (entry.name == _localTrashDirectoryName) {
        continue;
      }
      if (entry.isDirectory) {
        await _collectRecursiveImageFiles(entry.path, sink);
        continue;
      }
      if (_isVisibleImagePath(entry.path)) {
        sink.add(entry.path);
      }
    }
  }

  Future<double> _computeTotalSizeMbForFiles(List<String> filePaths) async {
    var total = 0;
    for (final path in filePaths) {
      total += await _fileLength(path);
    }
    return total / (1024 * 1024);
  }

  static List<String> archiveDisplayChapterNames(LocalLibraryComicItem item) {
    if (!item.isArchiveItem) return item.eps;
    return List<String>.generate(
      item.eps.length,
      (index) => buildArchiveChapterDisplayName(
        index: index,
        defaultNames: item.eps,
        realNames: item._archiveChapterRealNames,
      ),
    );
  }

  static String buildArchiveChapterDisplayName({
    required int index,
    required List<String> defaultNames,
    required List<String>? realNames,
  }) {
    if (index < 0 || index >= defaultNames.length) {
      return '';
    }
    final fallback = defaultNames[index];
    final realName = realNames != null && index < realNames.length
        ? realNames[index].trim()
        : '';
    if (realName.isEmpty) {
      return fallback;
    }
    if (!readArchiveUseChapterNumber()) {
      return realName;
    }
    if (fallback.trim().isEmpty || fallback == '全部') {
      return realName;
    }
    return '$fallback $realName';
  }
}

enum _CoverSourceReadability { readable, inaccessible, obsolete }

class _CoverStage {
  final List<bool Function()> consumers = [];
  late final Future<String?> result;
  bool get canContinue => consumers.any((isActive) => isActive());
}

class _Semaphore {
  _Semaphore(int maxCount) : _count = maxCount;

  int _count;
  final List<Completer<void>> _waiters = [];

  Future<void> acquire() async {
    if (_count > 0) {
      _count--;
      return;
    }
    final completer = Completer<void>();
    _waiters.add(completer);
    await completer.future;
  }

  void release() {
    if (_waiters.isNotEmpty) {
      final next = _waiters.removeAt(0);
      next.complete();
    } else {
      _count++;
    }
  }
}
