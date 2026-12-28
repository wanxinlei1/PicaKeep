/// 084 · 「已丢失的漫画」的判定、扫描与封面候选。
///
/// ## 判定谓词（085 A1，**不要改回「文件数 == 0」**）
///
/// 一条 `download.db` 记录算「已丢失」，当且仅当它的下载目录里
/// **递归页图数 == 0**。页图口径与阅读器 `DownloadManager.getComicLength`
/// （`download.dart:540-563`）一致：**只看图片文件、且文件名 stem 必须是纯数字**
/// （`cover.jpg` 这类非数字名不算页图）。
///
/// 为什么不是「文件数 == 0」：下载器**先写 `cover.jpg`、再下页图**
/// （`online_download_manager.dart:1822-1838`），所以「封面写完、页图没写、
/// 进程被杀」的目录是 **1 个文件**，按文件数判会被漏掉，但阅读器打开是 0 页。
/// 这类单独归为 [LostDownloadKind.coverOnly]。
///
/// 为什么必须递归：真机 141 个空壳里 56 个含一个空的 `1/` 子目录，浅层
/// `list().isEmpty` 会把它们当成「有内容」。
///
/// ## 三态 + 未知
///
/// - 目录不存在 → [LostDownloadKind.directoryMissing]
/// - 目录存在、递归页图 0、但有图片（封面）→ [LostDownloadKind.coverOnly]
/// - 目录存在、递归页图 0、没有任何图片 → [LostDownloadKind.emptyShell]
/// - 遍历抛异常 / 无法判定 → [LostDownloadKind.unknown]（**不入列表**，
///   页面只显示「N 项无法判定」，避免把权限问题伪造成「已丢失」）
/// - 找到任意一张页图 → [LostDownloadKind.intact]（**早退**，不数完）
///
/// ## 为什么扫描要分块 + 早退
///
/// 470 条记录递归遍历真机约 6.4 s。这里按 [lostDownloadScanBatchSize] 条一批
/// 放进 `Isolate.run`（先例 `cache_file_inventory.dart:107-113`），每批完成即
/// 向调用方 yield，已判定的条目先展示；`shouldStop` 在批与批之间生效。
/// root / Shizuku 档的 `listDirectoryEntries` 走平台通道（MethodChannel 不能
/// 跨 isolate），因此那一档在主 isolate 上逐条异步扫描。
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/painting.dart' show ImageProvider;
import 'package:path/path.dart' as p;

import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_directory_migration.dart'
    show kDownloadMigrationPartialSuffix;
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/favorite_source_id.dart';
import 'package:picakeep/foundation/local_cover_cache.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/privileged_storage_access.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';

/// 一条记录在磁盘上的判定结果。
enum LostDownloadKind {
  /// 目录不存在（db 有记录、磁盘没有目录）。
  directoryMissing,

  /// 目录存在、递归页图 0、没有任何图片文件（空壳）。
  emptyShell,

  /// 目录存在、递归页图 0，但至少有一张图片（通常只剩 `cover.jpg`）。
  ///
  /// 这就是「下载器先写封面、页图没写」的中间态，**算丢失**。
  coverOnly,

  /// 至少找到一张页图；不丢失。
  intact,

  /// 无法判定（遍历抛异常 / 权限问题）。默认不入列表。
  unknown,
}

/// 一条待判定的下载记录（扫描前）。
class LostDownloadCandidate {
  const LostDownloadCandidate({
    required this.item,
    required this.absoluteDirectory,
    required this.sizeMb,
  });

  /// 直接把 [DownloadedItem] 交给卡片/作者/来源解析复用，不自造 4 字段模型
  /// （085 A2）。
  final DownloadedItem item;

  /// `download.db.directory` 换算出的绝对目录。
  final String absoluteDirectory;

  /// db 的 size（MiB）。
  ///
  /// 直接消费 `DownloadedItem.comicSize` getter，不再二次解析：`download.db`
  /// 的 `size` 列声明 int、实际写入 double，各子类的 `fromMap` 解析方式并不统一
  /// （多数是 `toDouble` / `as num`，但 `CustomDownloadedItem.fromJson`
  /// 是 `comicSize = json["comicSize"]` 直接赋值，`download_model.dart:1231`）。
  /// 解析失败的行会先被 `getAll()` 的 try/catch 跳过，与已下载页同口径。
  final double sizeMb;

  String get id => item.id;

  String get title => item.name;
}

/// 扫描后的一条结果。[kind] 为 [LostDownloadKind.unknown] 时 [error] 带原因。
class LostDownloadEntry {
  const LostDownloadEntry({
    required this.item,
    required this.absoluteDirectory,
    required this.sizeMb,
    required this.kind,
    this.error,
  });

  final DownloadedItem item;
  final String absoluteDirectory;
  final double sizeMb;
  final LostDownloadKind kind;
  final String? error;

  String get id => item.id;

  String get title => item.name;

  String get directory => item.directory ?? '';

  /// 是否真正「丢失」（unknown 不算）。
  bool get isLost =>
      kind == LostDownloadKind.directoryMissing ||
      kind == LostDownloadKind.emptyShell ||
      kind == LostDownloadKind.coverOnly;

  LostDownloadEntry copyWith({LostDownloadKind? kind, String? error}) {
    return LostDownloadEntry(
      item: item,
      absoluteDirectory: absoluteDirectory,
      sizeMb: sizeMb,
      kind: kind ?? this.kind,
      error: error ?? this.error,
    );
  }
}

/// 扫描批大小。470 条 ≈ 15 个 isolate 批；批太大首屏等待长，太小 isolate
/// 启动开销占比高。
const int lostDownloadScanBatchSize = 32;

/// 目录列表函数接缝。生产是 `Directory.listSync(followLinks: false)`，
/// 测试可注入抛 [FileSystemException] 的实现来锁住「Link / 权限异常 → unknown」。
typedef LostDownloadDirectoryLister = List<FileSystemEntity> Function(
    String path);

/// 迁移残留名判定（与 `local_library_scan.dart:19-28` 的私有
/// `_isMigrationArtifactName` 同口径）。
///
/// 该函数是 `part of local_library.dart` 的私有实现，本文件不能 import；
/// 但漏掉这三类会让 `*.conflict_*` / `*.pixiv_pending_*` 冒充「丢失」。
bool isLostDownloadsMigrationArtifactName(String name) {
  final trimmed = name.trim();
  if (trimmed.isEmpty) {
    return false;
  }
  if (trimmed.endsWith(kDownloadMigrationPartialSuffix)) {
    return true;
  }
  if (RegExp(r'\.conflict_\d{13}(?:_\d+)?$').hasMatch(trimmed)) {
    return true;
  }
  return RegExp(r'\.pixiv_pending_[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-'
          r'[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
      .hasMatch(trimmed);
}

/// root / Shizuku 档必须走特权通道，否则「470 条全丢」（085 A5-7）。
///
/// 只在 Android 且设置开启时返回 true；非 Android 走 `dart:io`。
bool shouldUsePrivilegedLostDownloadsListing() {
  if (!Platform.isAndroid) {
    return false;
  }
  final root =
      normalizeAndroidRootMode(appdata.settings[androidRootModeSettingIndex]) ==
          '1';
  if (root) {
    return true;
  }
  return normalizeAndroidShizukuMode(
        appdata.settings[androidShizukuModeSettingIndex],
      ) ==
      '1';
}

/// Retries a list invalidated by a path switch or a same-path database reopen.
Future<({String root, List<DownloadedItem> items})> _readStableDownloadItems(
    String? downloadRoot) async {
  final manager = DownloadManager();
  for (var attempt = 0;; attempt++) {
    await manager.init();
    final source = (
      appdata.settings[22],
      manager.path,
      manager.dbFilePath,
      manager.databaseReadGeneration,
    );
    // Keep an explicit path override while retrying the current database.
    final root = (downloadRoot ?? manager.path ?? '').trim();
    final items = await manager.getAllAsync();
    if (source ==
        (
          appdata.settings[22],
          manager.path,
          manager.dbFilePath,
          manager.databaseReadGeneration,
        )) {
      return (root: root, items: items);
    }
    // An invalidated async list returns [], which must not be presented as
    // an empty library / "all intact". Retry a changed source, but report
    // continued churn instead of looping indefinitely while roots change.
    if (attempt >= 2) {
      throw StateError('下载目录在读取期间持续变化，请稍后重新扫描');
    }
    await Future<void>.delayed(Duration.zero);
  }
}

/// 从下载库收集待判定候选。先初始化，再读取同一根和连接代次的后台快照；
/// 切根或重开导致的作废结果不能作为「全部完好」的空库返回。
///
/// 列表已过滤回收站隐藏项并按目录去重，这里只补迁移残留过滤。
Future<List<LostDownloadCandidate>> collectLostDownloadCandidates({
  String? downloadRoot,
  List<DownloadedItem>? itemsOverride,
}) async {
  final List<DownloadedItem> items;
  final String root;
  if (itemsOverride != null) {
    items = itemsOverride;
    root = (downloadRoot ?? '').trim();
  } else {
    final snapshot = await _readStableDownloadItems(downloadRoot);
    root = snapshot.root;
    items = snapshot.items;
  }

  final normalizedRoot = root.isEmpty ? '' : _normalizePath(root);
  final seen = <String>{};
  final candidates = <LostDownloadCandidate>[];
  for (final item in items) {
    final rawDirectory = (item.directory ?? '').trim();
    if (rawDirectory.isEmpty) {
      continue;
    }
    if (isLostDownloadsMigrationArtifactName(_basename(rawDirectory))) {
      continue;
    }
    final absolute = _normalizePath(
      p.isAbsolute(rawDirectory)
          ? rawDirectory
          : p.join(normalizedRoot, rawDirectory),
    );
    // db 里的 directory 只能是下载根下的直接子项；越界的记录既无法安全扫描，
    // 也不该被「全部下载」命中。
    if (normalizedRoot.isNotEmpty &&
        !p.equals(absolute, normalizedRoot) &&
        !p.isWithin(normalizedRoot, absolute)) {
      continue;
    }
    if (!seen.add(_pathKey(absolute))) {
      continue;
    }
    candidates.add(
      LostDownloadCandidate(
        item: item,
        absoluteDirectory: absolute,
        sizeMb: item.comicSize ?? 0,
      ),
    );
  }
  return candidates;
}

/// 逐条扫描候选，按批 yield 结果（先判定的先展示）。
///
/// - [usePrivilegedListing]：root / Shizuku 档为 true，走
///   [PrivilegedStorageAccess.listDirectoryEntries]（平台通道，不能进 isolate）。
/// - [listDirectory]：测试接缝。传了它就不进 isolate（闭包不可跨 isolate）。
/// - [shouldStop]：在每批之间与特权通道每条之间检查；返回 true 即提前结束。
Stream<LostDownloadEntry> scanLostDownloadCandidates({
  required List<LostDownloadCandidate> candidates,
  bool usePrivilegedListing = false,
  LostDownloadDirectoryLister? listDirectory,
  int batchSize = lostDownloadScanBatchSize,
  bool useIsolate = true,
  bool Function()? shouldStop,
}) async* {
  if (candidates.isEmpty) {
    return;
  }
  if (usePrivilegedListing) {
    for (final candidate in candidates) {
      if (shouldStop?.call() == true) {
        return;
      }
      yield await _probeWithPrivilegedAccess(candidate);
    }
    return;
  }

  final lister = listDirectory ?? _defaultDirectoryLister;
  final effectiveBatch = math.max(1, batchSize);
  for (var start = 0; start < candidates.length; start += effectiveBatch) {
    if (shouldStop?.call() == true) {
      return;
    }
    final end = math.min(start + effectiveBatch, candidates.length);
    final chunk = candidates.sublist(start, end);
    final paths = [for (final candidate in chunk) candidate.absoluteDirectory];

    final List<_ProbeResult> probes;
    if (useIsolate && listDirectory == null) {
      // 只传路径进 isolate；DownloadedItem / App 状态不跨边界。
      List<_ProbeResult>? isolateProbes;
      try {
        final raw = await Isolate.run(
          () => _classifyPathsInIsolate(paths),
          debugName: 'lost-downloads-probe',
        );
        isolateProbes = [
          for (final item in raw)
            _ProbeResult(
              LostDownloadKind.values.byName(item[0]),
              item[1].isEmpty ? null : item[1],
            ),
        ];
      } catch (_) {
        // isolate 起不来时不能整页失败：退回主 isolate 逐条判（慢但可用）。
      }
      probes = isolateProbes ??
          [
            for (final path in paths) _classifyDirectory(path, lister),
          ];
    } else {
      probes = [
        for (final path in paths) _classifyDirectory(path, lister),
      ];
    }

    for (var i = 0; i < chunk.length; i++) {
      final candidate = chunk[i];
      final probe = probes[i];
      yield LostDownloadEntry(
        item: candidate.item,
        absoluteDirectory: candidate.absoluteDirectory,
        sizeMb: candidate.sizeMb,
        kind: probe.kind,
        error: probe.error,
      );
    }
  }
}

/// 单条判定（生产 / 测试共用）。异常一律 → [LostDownloadKind.unknown]。
@visibleForTesting
LostDownloadKind classifyLostDownloadDirectoryForTesting(
  String path, {
  LostDownloadDirectoryLister? listDirectory,
}) {
  return _classifyDirectory(path, listDirectory ?? _defaultDirectoryLister)
      .kind;
}

/// 统一封面缓存键：`current_download::<原始 id>::<绝对目录>`
/// （`local_library.dart:1181-1187`）。
///
/// 不能用 `CoverThumbnailCache`：它的键含「源文件 size + mtime」，源文件没了
/// 键就变，永远查不到（085 A3）。
String lostDownloadCoverEntryKey({
  required String originalId,
  required String absoluteDirectory,
}) {
  return LocalCoverCache.entryKeyFor(
    sourceId: 'current_download',
    originalId: originalId,
    sourceRelative: absoluteDirectory,
  );
}

/// 查询统一本地封面缓存；没有缓存返回 null。
Future<String?> lookupLostDownloadLocalCover(LostDownloadEntry entry) async {
  try {
    return await LocalCoverCache.lookup(
      lostDownloadCoverEntryKey(
        originalId: entry.item.id,
        absoluteDirectory: entry.absoluteDirectory,
      ),
    );
  } catch (_) {
    return null;
  }
}

/// 丢失正文不代表封面也已丢失：先复用作品来源和删除前保留副本，再读旧缓存或在线地址。
/// 不发详情请求，也不把解析结果路径另存到页面状态。
Future<ImageProvider<Object>?> resolveLostDownloadCover(
    LostDownloadEntry entry) async {
  final legacyPath = await lookupLostDownloadLocalCover(entry);
  final remote = lostDownloadRemoteCoverFor(entry.item);
  return resolveWorkCover(
    identity: downloadedCoverIdentity(entry.item),
    candidates: [entry.id],
    exactLocalId: entry.id,
    fallbackCover: legacyPath ?? remote?.url ?? '',
    headersBuilder: (_) => remote?.headers ?? const {},
  );
}

/// 一条可以显示的在线封面（record 自带 URL / JM 的确定性 URL）。
class LostDownloadRemoteCover {
  const LostDownloadRemoteCover(this.url, [this.headers]);

  final String url;
  final Map<String, String>? headers;
}

/// 从下载记录里取在线封面地址；没有可靠地址返回 null。
///
/// ## 为什么不发详情请求（与 085 A3 的「每本一次详情请求」不同）
///
/// 封面只是锦上添花，141 本各拉一次详情既慢又容易触发 JM 封禁 / EH 需登录。
/// 这里只用**记录里已经存在的来源 URL**：
/// - JM 的封面 URL 由 album id 确定性生成（`getJmCoverUrl`），只需 img 头；
/// - EH / NH / Hitomi / 绅士漫画的记录自带封面 URL；
/// - picacg 的 `thumbUrl` 是记录里的来源缩略图；
/// - 其它来源（含 Pixiv/Komiic 自定义记录）不猜，交给本地缓存。
///
/// 拉不到就是 null，卡片退回占位图，**绝不影响条目是否出现**。
LostDownloadRemoteCover? lostDownloadRemoteCoverFor(DownloadedItem item) {
  try {
    if (item is DownloadedJmComic) {
      final numeric = extractJmNumericId(item.id);
      if (numeric == null) {
        return null;
      }
      final url = getJmCoverUrl(numeric);
      if (_httpUrl(url) == null) {
        return null;
      }
      return LostDownloadRemoteCover(url, getJmImgHeaders());
    }
    if (item is NhentaiDownloadedComic) {
      final url = _httpUrl(item.cover);
      if (url == null) {
        return null;
      }
      return LostDownloadRemoteCover(
        url,
        const {'Referer': 'https://nhentai.net/'},
      );
    }
    if (item is DownloadedGallery) {
      final url = _httpUrl(item.coverPath);
      if (url == null) {
        return null;
      }
      final link = normalizeEhGalleryLink(item.link);
      if (link != null) {
        return LostDownloadRemoteCover(
          url.replaceFirst('s.exhentai.org', 'ehgt.org'),
          EhNetwork().galleryHeaders(link),
        );
      }
      return LostDownloadRemoteCover(
        url,
        const {'Referer': 'https://e-hentai.org/'},
      );
    }
    if (item is DownloadedHitomiComic) {
      final url = _httpUrl(item.cover);
      if (url == null) {
        return null;
      }
      return LostDownloadRemoteCover(
        url,
        const {'Referer': 'https://hitomi.la/'},
      );
    }
    if (item is DownloadedHtComic) {
      final url = _httpUrl(item.coverPath);
      if (url == null) {
        return null;
      }
      return LostDownloadRemoteCover(url);
    }
    if (item is DownloadedComic) {
      // picacg：thumbUrl 是来源缩略图；老记录可能为空。
      final url = _httpUrl(item.thumbUrl);
      if (url == null) {
        return null;
      }
      return LostDownloadRemoteCover(url);
    }
    if (item is CustomDownloadedItem) {
      final url = _httpUrl(item.cover);
      if (url == null) {
        return null;
      }
      return LostDownloadRemoteCover(url);
    }
  } catch (_) {
    // 封面解析失败不影响条目出现。
  }
  return null;
}

// ──────────────────────────────────────────────────────────────
//  内部实现
// ──────────────────────────────────────────────────────────────

class _ProbeResult {
  const _ProbeResult(this.kind, [this.error]);

  final LostDownloadKind kind;
  final String? error;
}

List<FileSystemEntity> _defaultDirectoryLister(String path) {
  return Directory(path).listSync(followLinks: false);
}

_ProbeResult _classifyDirectory(
  String directoryPath,
  LostDownloadDirectoryLister lister,
) {
  final bool directoryExists;
  try {
    directoryExists = Directory(directoryPath).existsSync();
  } catch (error) {
    return _ProbeResult(LostDownloadKind.unknown, '$error');
  }
  if (!directoryExists) {
    // Pixiv 打包开关会把一个作品落成 zip 文件（db.directory 是文件名）；
    // 文件在就不是「丢失」。
    try {
      if (File(directoryPath).existsSync()) {
        return const _ProbeResult(LostDownloadKind.intact);
      }
    } catch (_) {}
    return const _ProbeResult(LostDownloadKind.directoryMissing);
  }

  var sawImage = false;
  final pending = <String>[directoryPath];
  try {
    while (pending.isNotEmpty) {
      final current = pending.removeLast();
      for (final entity in lister(current)) {
        if (entity is Directory) {
          pending.add(entity.path);
          continue;
        }
        if (entity is! File) {
          // Link / socket 等：不跟随（避免链接环与越界），也不据此判丢失。
          continue;
        }
        final name = _basename(entity.path).toLowerCase();
        if (!_isPageImageName(name)) {
          if (_isAnyImageName(name)) {
            sawImage = true;
          }
          continue;
        }
        // 早退：找到第一张页图就够证明「没丢」。
        return const _ProbeResult(LostDownloadKind.intact);
      }
    }
  } on FileSystemException catch (error) {
    return _ProbeResult(LostDownloadKind.unknown, '$error');
  } catch (error) {
    return _ProbeResult(LostDownloadKind.unknown, '$error');
  }

  return _ProbeResult(
    sawImage ? LostDownloadKind.coverOnly : LostDownloadKind.emptyShell,
  );
}

/// isolate 入口：只吃路径、只吐 `[kind.name, error]`，不跨边界传对象。
List<List<String>> _classifyPathsInIsolate(List<String> paths) {
  final results = <List<String>>[];
  for (final path in paths) {
    final probe = _classifyDirectory(path, _defaultDirectoryLister);
    results.add([probe.kind.name, probe.error ?? '']);
  }
  return results;
}

Future<LostDownloadEntry> _probeWithPrivilegedAccess(
  LostDownloadCandidate candidate,
) async {
  final path = candidate.absoluteDirectory;
  LostDownloadEntry entry(LostDownloadKind kind, [String? error]) {
    return LostDownloadEntry(
      item: candidate.item,
      absoluteDirectory: path,
      sizeMb: candidate.sizeMb,
      kind: kind,
      error: error,
    );
  }

  try {
    final directoryExists = await PrivilegedStorageAccess.directoryExists(path);
    if (!directoryExists) {
      // root / Shizuku 的 `directoryExists` 走 native `[ -e ]`，对**文件**也会
      // 返回 true；zip 落盘的作品要靠这里的 `fileStat`（native `[ -f ]`，目录
      // 返回 null）才分得清。见下方空结果分支的同款兜底。
      return entry(
        await PrivilegedStorageAccess.fileStat(path) != null
            ? LostDownloadKind.intact
            : LostDownloadKind.directoryMissing,
      );
    }

    var sawImage = false;
    final pending = <String>[path];
    while (pending.isNotEmpty) {
      final current = pending.removeLast();
      // 特权通道在失败时返回空列表（与「空目录」不可区分）。root 档下先由
      // directoryExists 确认真实存在，因此空列表按空壳处理；真正的权限故障
      // 会由 directoryExists 返回 false → directoryMissing，仍可被页面看见。
      final children =
          await PrivilegedStorageAccess.listDirectoryEntries(current);
      for (final child in children) {
        if (child.isDirectory) {
          pending.add(child.path);
          continue;
        }
        final name = child.name.toLowerCase();
        if (_isPageImageName(name)) {
          return entry(LostDownloadKind.intact);
        }
        if (_isAnyImageName(name)) {
          sawImage = true;
        }
      }
    }
    // **P1-2**：`directoryExists` 对 zip 文件也返回 true（native `[ -e ]`），
    // 而 `listDirectoryEntries` 对文件路径会报 `__PICAKKEEP_NOTDIR__`，
    // Dart 包装吞掉异常后返回空列表 → 不补这一刀就会把 Pixiv 打包 zip 判成
    // `emptyShell`。`fileStat` 在 native 侧用 `[ -f ]`，目录返回 null，
    // 非空即「文件还在」，与 dart:io 分支（`Directory` 不存在但 `File` 存在
    // → intact）同口径。
    if (await PrivilegedStorageAccess.fileStat(path) != null) {
      return entry(LostDownloadKind.intact);
    }
    return entry(
      sawImage ? LostDownloadKind.coverOnly : LostDownloadKind.emptyShell,
    );
  } catch (error) {
    return entry(LostDownloadKind.unknown, '$error');
  }
}

bool _isAnyImageName(String name) {
  return name.endsWith('.jpg') ||
      name.endsWith('.jpeg') ||
      name.endsWith('.png') ||
      name.endsWith('.webp');
}

bool _isPageImageName(String name) {
  if (!_isAnyImageName(name)) {
    return false;
  }
  final dot = name.lastIndexOf('.');
  if (dot <= 0) {
    return false;
  }
  // 与 `download.dart:556-558` 完全一致：stem 必须能被 int 解析。
  return int.tryParse(name.substring(0, dot)) != null;
}

String _basename(String path) {
  final normalized = path.replaceAll('\\', '/');
  final segments = normalized.split('/').where((e) => e.isNotEmpty).toList();
  return segments.isEmpty ? path : segments.last;
}

String _normalizePath(String path) {
  final normalized = p.normalize(path);
  return normalized.length > 1 && normalized.endsWith(p.separator)
      ? normalized.substring(0, normalized.length - 1)
      : normalized;
}

String _pathKey(String path) => Platform.isWindows ? path.toLowerCase() : path;

String? _httpUrl(String raw) {
  final value = raw.trim();
  if (value.isEmpty) {
    return null;
  }
  final uri = Uri.tryParse(value);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    return null;
  }
  return value;
}
