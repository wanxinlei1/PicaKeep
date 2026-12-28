/// Pixiv 下载根合并的**内容只读内核**（目录 / ZIP / 单图）。
///
/// 职责与边界：
/// - [buildEntityManifest] 只读扫描实体，返回可 JSON 往返、可逐字段比较的
///   [PixivEntityManifest]；**不写盘、不落地解压、不跟随链接**。
/// - ZIP 使用合并专用的**原始中央目录解析** + 流式解压哈希。阅读层的
///   `ArchiveReadingService.getIndex` 会过滤隐藏条目并可能给出 size=0 的缓存
///   结果，不能作为合并的全量内容判据；这里不做任何过滤，隐藏条目、
///   `__MACOSX` 等都参与 manifest。
/// - 不使用整 zip 文件哈希代替内部内容：同内容不同压缩参数/时间戳/顺序的
///   zip 必须判等；整文件哈希只记录在 `wholeFileSha256` 里，供复制后校验
///   “目标 zip 与源 zip 字节相同”。
/// - 所有上限是常量（`kMergeZipMax*`），不是配置。超限、zip-slip、加密、
///   损坏、重复/大小写冲突、符号链接等一律以 [PixivMergeContentException]
///   显式失败（reason 码与 `MergeReasonCode` 的 wire 名一致），绝不返回
///   部分 manifest。
///
/// 本文件不依赖 Flutter，也不依赖合并上层模型，可在后台 isolate 中直接调用。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// 判断内容等价时的实体物理形态。
///
/// 形态只由实体本身决定：目录、`.zip` 普通文件、受支持图片扩展名的普通文件；
/// 链接、缺失、其它扩展、FIFO/socket 等为 [unknown]。不同形态永远不互相等价。
enum PixivForm {
  directory,
  zip,
  singleImage,
  unknown,
}

/// [PixivForm] 与 JSON/报告里的稳定字符串。
extension PixivFormWire on PixivForm {
  String get wire => switch (this) {
        PixivForm.directory => 'directory',
        PixivForm.zip => 'zip',
        PixivForm.singleImage => 'singleImage',
        PixivForm.unknown => 'unknown',
      };
}

PixivForm pixivFormFromWire(Object? value) {
  final wire = value?.toString();
  for (final form in PixivForm.values) {
    if (form.wire == wire) return form;
  }
  return PixivForm.unknown;
}

/// ZIP 安全读取限额（计划 §6.2，冻结常量，不做配置项）。
const int kMergeZipMaxEntries = 100000;
const int kMergeZipMaxEntryBytes = 8 * 1024 * 1024 * 1024;
const int kMergeZipMaxTotalBytes = 32 * 1024 * 1024 * 1024;
const int kMergeZipMaxPathBytes = 2048;
const int kMergeZipMaxPathDepth = 64;

/// 内部读缓冲上限；与限额无关，只用于流式分块。
const int kMergeContentReadChunkBytes = 256 * 1024;

/// EOCD 固定 22 字节 + 最长 65535 字节注释。
const int _kZipMaxEocdSearchBytes = 22 + 0xFFFF;

/// 目录/单图/zip 的 manifest JSON schema 版本。
const int kPixivEntityManifestSchemaVersion = 1;

/// 内容阶段使用的稳定原因码（wire 名）。
///
/// 与 `pixiv_library_merge_models.dart` 的 `MergeReasonCode` 同值；
/// 这里单独成类是为了让本文件不反向依赖上层模型。
abstract final class PixivMergeContentReason {
  static const String entityMissing = 'entityMissing';
  static const String entityUnreadable = 'entityUnreadable';
  static const String formUnsupported = 'formUnsupported';
  static const String containsLink = 'containsLink';
  static const String emptyDirectory = 'emptyDirectory';
  static const String pathInvalid = 'pathInvalid';
  static const String zipEncrypted = 'zipEncrypted';
  static const String zipCorrupt = 'zipCorrupt';
  static const String zipUnsafeEntry = 'zipUnsafeEntry';
  static const String zipDuplicateEntry = 'zipDuplicateEntry';
  static const String zipTooLarge = 'zipTooLarge';
  static const String zipTooManyEntries = 'zipTooManyEntries';
  static const String zipEmpty = 'zipEmpty';
  static const String zipUnsupportedEntry = 'zipUnsupportedEntry';
  static const String zipReadFailed = 'zipReadFailed';
}

/// 内容扫描/校验失败的显式载体。
///
/// `reason` 是稳定 wire 码，调用方映射为该项 `conflict` 的 `MergeReasonCode`
/// 或执行期 `failedReason`；`message` 只用于报告/调试，不能拿来判等。
class PixivMergeContentException implements Exception {
  const PixivMergeContentException({
    required this.reason,
    required this.message,
    this.path,
    this.cause,
  });

  final String reason;
  final String message;
  final String? path;
  final Object? cause;

  @override
  String toString() {
    final where = path == null ? '' : ' [$path]';
    final why = cause == null ? '' : ' cause=$cause';
    return 'PixivMergeContentException($reason): $message$where$why';
  }
}

/// manifest 中的一个条目（文件或显式目录）。
///
/// 目录条目固定 `size=0`、`sha256=''`、`isDirectory=true`；文件条目录真实
/// 字节数与内容 sha256（0 字节文件使用空内容的 sha256）。路径是相对路径，
/// 统一 `/` 分隔，**不带**目录条目的末尾斜杠（与 zip 原始条目名不同）。
class PixivManifestEntry {
  const PixivManifestEntry({
    required this.path,
    required this.size,
    required this.sha256,
    required this.isDirectory,
  });

  final String path;
  final int size;
  final String sha256;
  final bool isDirectory;

  Map<String, Object?> toJson() => <String, Object?>{
        'path': path,
        'size': size,
        'sha256': sha256,
        'isDirectory': isDirectory,
      };

  factory PixivManifestEntry.fromJson(Map<String, Object?> json) {
    final path = json['path']?.toString() ?? '';
    final size = _readInt(json['size']) ?? 0;
    final isDirectory = json['isDirectory'] == true;
    final sha256 = json['sha256']?.toString() ?? '';
    if (!isValidPixivManifestEntryPath(path)) {
      throw FormatException('manifest 条目路径不合法：$path');
    }
    if (size < 0) throw const FormatException('manifest 条目 size 不能为负');
    if (isDirectory && (size != 0 || sha256.isNotEmpty)) {
      throw FormatException('manifest 目录条目必须 size=0 且 sha256 为空：$path');
    }
    if (!isDirectory && !_isSha256Hex(sha256)) {
      throw FormatException('manifest 文件条目缺少合法 sha256：$path');
    }
    return PixivManifestEntry(
      path: path,
      size: size,
      sha256: sha256,
      isDirectory: isDirectory,
    );
  }

  PixivManifestEntry copyWith({
    String? path,
    int? size,
    String? sha256,
    bool? isDirectory,
  }) {
    return PixivManifestEntry(
      path: path ?? this.path,
      size: size ?? this.size,
      sha256: sha256 ?? this.sha256,
      isDirectory: isDirectory ?? this.isDirectory,
    );
  }
}

/// 清单的轻量摘要（journal/报告只存它，不存完整条目表）。
///
/// `canonicalDigest` 是排序后的 `form + entries` 规范 JSON 的 sha256；
/// 等价判定只比较 `form` 与它，不比较 `wholeFileSha256`（zip 的压缩参数、
/// 时间戳、顺序不同会导致整文件哈希不同，但内部内容相同）。
class PixivManifestSummary {
  const PixivManifestSummary({
    required this.form,
    required this.canonicalDigest,
    this.fileCount = 0,
    this.directoryCount = 0,
    this.contentBytes = 0,
    this.wholeFileBytes = 0,
    this.wholeFileSha256,
  });

  final PixivForm form;
  final String canonicalDigest;

  /// 文件条目数（不含目录条目）。
  final int fileCount;

  /// 显式目录条目数。
  final int directoryCount;

  /// 文件内容字节合计（zip 为解压后合计，目录为各文件长度合计）。
  final int contentBytes;

  /// zip/单图为整文件字节数；目录为内容字节合计（方便统一作为复制字节）。
  final int wholeFileBytes;

  /// zip/单图为整文件 sha256；目录没有“整文件”，为 null。
  final String? wholeFileSha256;

  /// 复制/估算需要写入目标的实际字节数。
  int get copyBytes =>
      form == PixivForm.directory ? contentBytes : wholeFileBytes;

  factory PixivManifestSummary.fromManifest(PixivEntityManifest manifest) {
    return PixivManifestSummary(
      form: manifest.form,
      canonicalDigest: manifest.canonicalDigest,
      fileCount: manifest.fileCount,
      directoryCount: manifest.directoryCount,
      contentBytes: manifest.contentBytes,
      wholeFileBytes: manifest.copyBytes,
      wholeFileSha256: manifest.wholeFileSha256,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'form': form.wire,
        'canonicalDigest': canonicalDigest,
        'fileCount': fileCount,
        'directoryCount': directoryCount,
        'contentBytes': contentBytes,
        'wholeFileBytes': wholeFileBytes,
        'wholeFileSha256': wholeFileSha256,
      };

  factory PixivManifestSummary.fromJson(Map<String, Object?> json) {
    return PixivManifestSummary(
      form: pixivFormFromWire(json['form']),
      canonicalDigest: json['canonicalDigest']?.toString() ?? '',
      fileCount: _readInt(json['fileCount']) ?? 0,
      directoryCount: _readInt(json['directoryCount']) ?? 0,
      contentBytes: _readInt(json['contentBytes']) ?? 0,
      wholeFileBytes: _readInt(json['wholeFileBytes']) ?? 0,
      wholeFileSha256: json['wholeFileSha256']?.toString(),
    );
  }
}

/// 一个实体（目录 / zip / 单图）的完整内容 manifest。
///
/// JSON 往返时重新计算 `canonicalDigest`，若存档里的 digest 与之不符会抛
/// [FormatException]（不静默接受被篡改/损坏的 manifest）。
class PixivEntityManifest {
  PixivEntityManifest({
    required this.form,
    required List<PixivManifestEntry> entries,
    this.wholeFileBytes,
    this.wholeFileSha256,
  })  : entries = List<PixivManifestEntry>.unmodifiable(
          _sortedEntries(entries),
        ),
        canonicalDigest = _canonicalDigest(form, entries) {
    if (form == PixivForm.unknown) {
      throw ArgumentError.value(form, 'form', 'unknown 形态没有内容 manifest');
    }
    for (var index = 1; index < this.entries.length; index++) {
      if (this.entries[index - 1].path == this.entries[index].path) {
        throw FormatException('manifest 含重复条目路径：${this.entries[index].path}');
      }
    }
  }

  final PixivForm form;

  /// 按 `path` 升序排序的**全量条目**（文件 + 显式目录；含隐藏条目）。
  final List<PixivManifestEntry> entries;

  /// zip/单图的整文件字节数；目录为 null。
  final int? wholeFileBytes;

  /// zip/单图的整文件 sha256；目录为 null。
  final String? wholeFileSha256;

  /// 规范 manifest JSON 的 sha256（等价判定的唯一摘要）。
  final String canonicalDigest;

  List<PixivManifestEntry> get files => [
        for (final entry in entries)
          if (!entry.isDirectory) entry,
      ];

  /// 显式目录条目路径（不推断隐式父目录）。
  List<String> get directories => [
        for (final entry in entries)
          if (entry.isDirectory) entry.path,
      ];

  int get fileCount => entries.where((entry) => !entry.isDirectory).length;

  int get directoryCount => entries.where((entry) => entry.isDirectory).length;

  int get contentBytes {
    var total = 0;
    for (final entry in entries) {
      if (!entry.isDirectory) total += entry.size;
    }
    return total;
  }

  /// 实际需要复制到目标的字节数：目录取内容合计，zip/单图取整文件长度。
  int get copyBytes => wholeFileBytes ?? contentBytes;

  String get canonicalManifestJson => _canonicalJson(form, entries);

  Map<String, Object?> toJson() => <String, Object?>{
        'schemaVersion': kPixivEntityManifestSchemaVersion,
        'form': form.wire,
        'entries': [for (final entry in entries) entry.toJson()],
        'wholeFileBytes': wholeFileBytes,
        'wholeFileSha256': wholeFileSha256,
        'canonicalDigest': canonicalDigest,
      };

  factory PixivEntityManifest.fromJson(Map<String, Object?> json) {
    final schema = _readInt(json['schemaVersion']);
    if (schema != null && schema != kPixivEntityManifestSchemaVersion) {
      throw FormatException('不支持的 manifest schemaVersion：$schema');
    }
    final form = pixivFormFromWire(json['form']);
    if (form == PixivForm.unknown) {
      throw FormatException('manifest form 不合法：${json['form']}');
    }
    final rawEntries = json['entries'];
    if (rawEntries is! List) throw const FormatException('manifest 缺少 entries');
    final entries = <PixivManifestEntry>[
      for (final raw in rawEntries)
        PixivManifestEntry.fromJson(
          (raw as Map).map((key, value) => MapEntry(key.toString(), value)),
        ),
    ];
    final manifest = PixivEntityManifest(
      form: form,
      entries: entries,
      wholeFileBytes: _readInt(json['wholeFileBytes']),
      wholeFileSha256: json['wholeFileSha256']?.toString(),
    );
    final storedDigest = json['canonicalDigest']?.toString();
    if (storedDigest != null &&
        storedDigest.isNotEmpty &&
        storedDigest != manifest.canonicalDigest) {
      throw const FormatException('manifest canonicalDigest 与内容不一致');
    }
    return manifest;
  }
}

/// 两个 manifest 是否内容等价：同形态 + 同 canonical digest。
///
/// 不比较整 zip 的压缩后字节、时间戳、压缩参数、条目顺序；也不同形态互认。
/// 单图按计划 §6.1 只比较文件长度 + 整体 sha256（内部条目里的 basename 仅
/// 供展示与落名规则，不参与单图内容等价；文件名必须等于源 `directory` 是
/// move 发布路径的约束，不是 duplicate 判据）。
bool manifestsEqual(PixivEntityManifest a, PixivEntityManifest b) {
  return a.form == b.form && a.canonicalDigest == b.canonicalDigest;
}

/// 文件集（路径/大小/sha256）与目录集合逐项全等（显式、便于断言与报告）。
///
/// 单图没有相对路径集合（名字是外壳，不是内容条目），故只比较大小/sha256；
/// 其它形态比较 path/size/sha256/isDirectory 全部字段；形态不同直接不等。
bool sameEntryList(PixivEntityManifest a, PixivEntityManifest b) {
  if (a.form != b.form) return false;
  if (a.entries.length != b.entries.length) return false;
  for (var i = 0; i < a.entries.length; i++) {
    final left = a.entries[i];
    final right = b.entries[i];
    final pathDiffers =
        a.form != PixivForm.singleImage && left.path != right.path;
    if (pathDiffers ||
        left.size != right.size ||
        left.sha256 != right.sha256 ||
        left.isDirectory != right.isDirectory) {
      return false;
    }
  }
  return true;
}

/// manifest 内的相对路径是否安全（`/` 分隔、无绝对路径/`..`/空段/控制字符）。
///
/// 同时执行 zip 的字节长度/嵌套深度上限。目录扫描生成 path 与 worker 使用
/// 反序列化 manifest 落盘之前都过这一关，避免把不可信 path 拼进文件路径。
bool isValidPixivManifestEntryPath(String path) {
  if (path.isEmpty) return false;
  if (path.startsWith('/') || path.endsWith('/')) return false;
  if (path.contains('\\') || path.contains(':')) return false;
  for (final unit in path.codeUnits) {
    if (unit < 0x20 || unit == 0x7f) return false;
  }
  if (utf8.encode(path).length > kMergeZipMaxPathBytes) return false;
  final segments = path.split('/');
  if (segments.length > kMergeZipMaxPathDepth) return false;
  for (final segment in segments) {
    if (segment.isEmpty || segment == '.' || segment == '..') return false;
  }
  return true;
}

/// 只按物理形态判断（`followLinks:false`）；缺失/链接/不支持扩展返回 unknown。
Future<PixivForm> detectPixivForm(String path) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type == FileSystemEntityType.directory) return PixivForm.directory;
  if (type != FileSystemEntityType.file) return PixivForm.unknown;
  final lower = p.basename(path).toLowerCase();
  if (lower.endsWith('.zip')) return PixivForm.zip;
  const imageExtensions = {'.jpg', '.jpeg', '.png', '.webp'};
  if (imageExtensions.contains(p.extension(lower))) {
    return PixivForm.singleImage;
  }
  return PixivForm.unknown;
}

/// 构建实体的内容 manifest（只读；不跟随链接、不写盘、不解压到磁盘）。
///
/// 失败统一抛 [PixivMergeContentException]：
/// - 缺失 → `entityMissing`；链接（根或内部任意一层）→ `containsLink`；
/// - 不支持形态/扩展 → `formUnsupported`；
/// - 目录无任何文件（即使有空子目录）→ `emptyDirectory`；
/// - 读取失败 → `entityUnreadable`；zip 安全异常见 [PixivMergeContentReason]。
Future<PixivEntityManifest> buildEntityManifest(String path) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    throw PixivMergeContentException(
      reason: PixivMergeContentReason.entityMissing,
      message: '实体不存在',
      path: path,
    );
  }
  if (type == FileSystemEntityType.link) {
    throw PixivMergeContentException(
      reason: PixivMergeContentReason.containsLink,
      message: '实体是链接，不跟随也不导入',
      path: path,
    );
  }
  if (type == FileSystemEntityType.directory) {
    return _buildDirectoryManifest(path);
  }
  if (type == FileSystemEntityType.file) {
    final lower = p.basename(path).toLowerCase();
    if (lower.endsWith('.zip')) return _buildZipManifest(path);
    const imageExtensions = {'.jpg', '.jpeg', '.png', '.webp'};
    if (imageExtensions.contains(p.extension(lower))) {
      return _buildSingleImageManifest(path);
    }
  }
  throw PixivMergeContentException(
    reason: PixivMergeContentReason.formUnsupported,
    message: '不支持的实体形态或扩展名',
    path: path,
  );
}

Future<PixivEntityManifest> _buildSingleImageManifest(String path) async {
  final basename = p.basename(path);
  if (!isValidPixivManifestEntryPath(basename)) {
    throw PixivMergeContentException(
      reason: PixivMergeContentReason.pathInvalid,
      message: '单图文件名不是安全的相对路径条目',
      path: path,
    );
  }
  final digest = await _hashWholeFile(path);
  final entry = PixivManifestEntry(
    path: basename,
    size: digest.size,
    sha256: digest.sha256,
    isDirectory: false,
  );
  return PixivEntityManifest(
    form: PixivForm.singleImage,
    entries: [entry],
    wholeFileBytes: digest.size,
    wholeFileSha256: digest.sha256,
  );
}

Future<PixivEntityManifest> _buildDirectoryManifest(String rootPath) async {
  final entries = <PixivManifestEntry>[];
  var fileCount = 0;

  Future<void> walk(Directory directory, String prefix) async {
    final children = <FileSystemEntity>[];
    try {
      await for (final child in directory.list(followLinks: false)) {
        children.add(child);
      }
    } on FileSystemException catch (error) {
      throw PixivMergeContentException(
        reason: PixivMergeContentReason.entityUnreadable,
        message: '目录无法读取：${error.message}',
        path: directory.path,
        cause: error,
      );
    }
    children.sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));

    for (final child in children) {
      final name = p.basename(child.path);
      final relative = prefix.isEmpty ? name : '$prefix/$name';
      if (child is Link) {
        throw PixivMergeContentException(
          reason: PixivMergeContentReason.containsLink,
          message: '目录内含链接，不跟随也不导入',
          path: child.path,
        );
      }
      if (child is Directory) {
        if (!isValidPixivManifestEntryPath(relative)) {
          throw PixivMergeContentException(
            reason: PixivMergeContentReason.pathInvalid,
            message: '目录相对路径不安全或超出合并 manifest 限制',
            path: child.path,
          );
        }
        entries.add(PixivManifestEntry(
          path: relative,
          size: 0,
          sha256: '',
          isDirectory: true,
        ));
        await walk(child, relative);
      } else if (child is File) {
        if (!isValidPixivManifestEntryPath(relative)) {
          throw PixivMergeContentException(
            reason: PixivMergeContentReason.pathInvalid,
            message: '文件相对路径不安全或超出合并 manifest 限制',
            path: child.path,
          );
        }
        final digest = await _hashWholeFile(child.path);
        fileCount++;
        entries.add(PixivManifestEntry(
          path: relative,
          size: digest.size,
          sha256: digest.sha256,
          isDirectory: false,
        ));
      } else {
        // FIFO/socket 等既不是普通文件也不是目录的实体，一律不猜内容。
        throw PixivMergeContentException(
          reason: PixivMergeContentReason.formUnsupported,
          message: '目录内含不支持的实体类型',
          path: child.path,
        );
      }
    }
  }

  await walk(Directory(rootPath), '');
  if (fileCount == 0) {
    throw PixivMergeContentException(
      reason: PixivMergeContentReason.emptyDirectory,
      message: '目录没有任何普通文件，不是完整作品',
      path: rootPath,
    );
  }
  return PixivEntityManifest(form: PixivForm.directory, entries: entries);
}

// ---------------------------------------------------------------------------
// ZIP 原始中央目录解析（合并专用，不走阅读层过滤后的索引）
// ---------------------------------------------------------------------------

class _ZipParseFailure implements Exception {
  const _ZipParseFailure(this.reason, this.message, {this.path, this.cause});

  final String reason;
  final String message;
  final String? path;
  final Object? cause;

  @override
  String toString() => '_ZipParseFailure($reason): $message';
}

PixivMergeContentException _contentErrorFromZipFailure(
  _ZipParseFailure error,
  String archivePath,
) {
  return PixivMergeContentException(
    reason: error.reason,
    message: error.message,
    path: error.path ?? archivePath,
    cause: error.cause,
  );
}

class _ZipEntry {
  _ZipEntry({
    required this.path,
    required this.method,
    required this.crc32,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localHeaderOffset,
    required this.isDirectory,
  });

  final String path;
  final int method;
  final int crc32;
  final int compressedSize;
  final int uncompressedSize;
  final int localHeaderOffset;
  final bool isDirectory;
}

Future<PixivEntityManifest> _buildZipManifest(String path) async {
  final RandomAccessFile file;
  try {
    file = await File(path).open();
  } on FileSystemException catch (error) {
    throw PixivMergeContentException(
      reason: PixivMergeContentReason.zipReadFailed,
      message: 'ZIP 无法打开：${error.message}',
      path: path,
      cause: error,
    );
  }

  try {
    final directories = <PixivManifestEntry>[];
    final fileEntries = <_ZipEntry>[];
    final int centralDirectoryOffset;
    try {
      centralDirectoryOffset =
          await _parseZipEntries(file, path, directories, fileEntries);
    } on _ZipParseFailure catch (error) {
      throw _contentErrorFromZipFailure(error, path);
    } on FileSystemException catch (error) {
      throw PixivMergeContentException(
        reason: PixivMergeContentReason.zipReadFailed,
        message: '读取 ZIP 失败：${error.message}',
        path: path,
        cause: error,
      );
    }

    // 路径与文件名/目录名祖孙冲突：会抽出“a 是文件又是目录”的危险结构。
    final filePaths = <String>{for (final entry in fileEntries) entry.path};
    final allPaths = <String>[
      for (final entry in fileEntries) entry.path,
      for (final entry in directories) entry.path,
    ];
    for (final entryPath in allPaths) {
      var cursor = entryPath;
      while (true) {
        final slash = cursor.lastIndexOf('/');
        if (slash < 0) break;
        cursor = cursor.substring(0, slash);
        if (filePaths.contains(cursor)) {
          throw PixivMergeContentException(
            reason: PixivMergeContentReason.zipUnsafeEntry,
            message: 'ZIP 条目路径与文件条目冲突：$cursor',
            path: path,
          );
        }
      }
    }

    final manifestEntries = <PixivManifestEntry>[...directories];
    try {
      for (final entry in fileEntries) {
        final digest =
            await _hashZipEntry(file, path, entry, centralDirectoryOffset);
        manifestEntries.add(PixivManifestEntry(
          path: entry.path,
          size: entry.uncompressedSize,
          sha256: digest,
          isDirectory: false,
        ));
      }
    } on _ZipParseFailure catch (error) {
      throw _contentErrorFromZipFailure(error, path);
    }

    final whole = await _hashWholeFile(path);
    if (whole.size != await file.length()) {
      throw PixivMergeContentException(
        reason: PixivMergeContentReason.zipReadFailed,
        message: 'ZIP 在扫描期间发生变化',
        path: path,
      );
    }
    return PixivEntityManifest(
      form: PixivForm.zip,
      entries: manifestEntries,
      wholeFileBytes: whole.size,
      wholeFileSha256: whole.sha256,
    );
  } finally {
    try {
      await file.close();
    } catch (_) {
      // 读取已经结束；关闭失败不覆盖真正的解析错误，也不伪造成功。
    }
  }
}

Future<int> _parseZipEntries(
  RandomAccessFile file,
  String archivePath,
  List<PixivManifestEntry> directories,
  List<_ZipEntry> fileEntries,
) async {
  final fileLength = await file.length();
  if (fileLength < 22) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, 'ZIP 过短，缺少 EOCD');
  }

  final tailLength = fileLength < _kZipMaxEocdSearchBytes
      ? fileLength
      : _kZipMaxEocdSearchBytes;
  final tailOffset = fileLength - tailLength;
  await file.setPosition(tailOffset);
  final tail = await file.read(tailLength);
  if (tail.length != tailLength) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, 'ZIP 尾部读取不完整');
  }

  var eocdRelation = -1;
  for (var i = tail.length - 22; i >= 0; i--) {
    if (tail[i] == 0x50 &&
        tail[i + 1] == 0x4b &&
        tail[i + 2] == 0x05 &&
        tail[i + 3] == 0x06) {
      final commentLength = _u16(tail, i + 20);
      if (i + 22 + commentLength == tail.length) {
        eocdRelation = i;
        break;
      }
    }
  }
  if (eocdRelation < 0) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, '未找到结构完整的 EOCD');
  }
  final eocd = Uint8List.sublistView(tail, eocdRelation, eocdRelation + 22);
  var diskNumber = _u16(eocd, 4);
  var cdDisk = _u16(eocd, 6);
  var entriesOnDisk = _u16(eocd, 8);
  var totalEntries = _u16(eocd, 10);
  var cdSize = _u32(eocd, 12);
  var cdOffset = _u32(eocd, 16);

  final needsZip64 = diskNumber == 0xFFFF ||
      cdDisk == 0xFFFF ||
      entriesOnDisk == 0xFFFF ||
      totalEntries == 0xFFFF ||
      cdSize == 0xFFFFFFFF ||
      cdOffset == 0xFFFFFFFF;
  if (needsZip64) {
    final zip64 =
        await _readZip64Directory(file, fileLength, tailOffset + eocdRelation);
    diskNumber = zip64.diskNumber;
    cdDisk = zip64.cdDisk;
    entriesOnDisk = zip64.entriesOnDisk;
    totalEntries = zip64.totalEntries;
    cdSize = zip64.cdSize;
    cdOffset = zip64.cdOffset;
  }

  if (totalEntries < 0 || entriesOnDisk < 0 || cdSize < 0 || cdOffset < 0) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, 'ZIP64 数值非法');
  }
  if (diskNumber != 0 || cdDisk != 0 || entriesOnDisk != totalEntries) {
    throw const _ZipParseFailure(
      PixivMergeContentReason.zipUnsupportedEntry,
      '不支持多卷/分卷 ZIP',
    );
  }
  if (totalEntries > kMergeZipMaxEntries) {
    throw _ZipParseFailure(
      PixivMergeContentReason.zipTooManyEntries,
      'ZIP 条目数 $totalEntries 超过上限 $kMergeZipMaxEntries',
    );
  }
  if (totalEntries == 0) {
    throw const _ZipParseFailure(PixivMergeContentReason.zipEmpty, 'ZIP 为空');
  }
  if (cdOffset > fileLength || cdSize > fileLength - cdOffset) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, 'ZIP 中央目录越界');
  }
  final cdEnd = cdOffset + cdSize;

  final seenLowerPaths = <String>{};
  var position = cdOffset;
  var totalUncompressed = 0;

  for (var index = 0; index < totalEntries; index++) {
    if (position + 46 > cdEnd) {
      throw const _ZipParseFailure(
          PixivMergeContentReason.zipCorrupt, 'ZIP 中央目录被截断');
    }
    await file.setPosition(position);
    final header = await file.read(46);
    if (header.length != 46) {
      throw const _ZipParseFailure(
          PixivMergeContentReason.zipCorrupt, 'ZIP 中央目录头读取不完整');
    }
    if (_u32(header, 0) != 0x02014b50) {
      throw const _ZipParseFailure(
          PixivMergeContentReason.zipCorrupt, 'ZIP 中央目录签名错误');
    }
    final flags = _u16(header, 8);
    var method = _u16(header, 10);
    final crc32 = _u32(header, 16);
    var compressedSize = _u32(header, 20);
    var uncompressedSize = _u32(header, 24);
    final nameLength = _u16(header, 28);
    final extraLength = _u16(header, 30);
    final commentLength = _u16(header, 32);
    var diskStart = _u16(header, 34);
    final externalAttributes = _u32(header, 38);
    var localHeaderOffset = _u32(header, 42);
    final recordEnd = position + 46 + nameLength + extraLength + commentLength;
    if (recordEnd > cdEnd) {
      throw const _ZipParseFailure(
          PixivMergeContentReason.zipCorrupt, 'ZIP 中央目录条目越界');
    }

    final nameAndExtra = await file.read(nameLength + extraLength);
    if (nameAndExtra.length != nameLength + extraLength) {
      throw const _ZipParseFailure(
          PixivMergeContentReason.zipCorrupt, 'ZIP 条目名读取不完整');
    }
    final rawName = Uint8List.sublistView(nameAndExtra, 0, nameLength);
    final extra = Uint8List.sublistView(nameAndExtra, nameLength);
    position = recordEnd;

    if (rawName.isEmpty) {
      throw const _ZipParseFailure(
        PixivMergeContentReason.zipUnsafeEntry,
        'ZIP 条目路径为空',
      );
    }
    if (rawName.length > kMergeZipMaxPathBytes) {
      throw const _ZipParseFailure(
        PixivMergeContentReason.zipUnsafeEntry,
        'ZIP 条目路径超过字节上限',
      );
    }

    // 加密先判：加密条目的文件名/内容都不参与解密或猜测。
    final strongEncrypted = (flags & 0x0040) != 0;
    final maskedDirectory = (flags & 0x2000) != 0;
    final encryptedFlag = (flags & 0x0001) != 0;
    var aesExtra = false;
    final zip64Values = <int>[];
    var extraCursor = 0;
    while (extraCursor + 4 <= extra.length) {
      final headerId = _u16(extra, extraCursor);
      final dataSize = _u16(extra, extraCursor + 2);
      final dataStart = extraCursor + 4;
      final dataEnd = dataStart + dataSize;
      if (dataEnd > extra.length) {
        throw const _ZipParseFailure(
            PixivMergeContentReason.zipCorrupt, 'ZIP extra 字段越界');
      }
      if (headerId == 0x0001) {
        var cursor = dataStart;
        while (cursor + 8 <= dataEnd) {
          zip64Values.add(_u64(extra, cursor));
          cursor += 8;
        }
      } else if (headerId == 0x9901) {
        aesExtra = true;
        // AES extra 的 7 字节数据里还带真实压缩方法；这里只做加密判定，不尝试解密。
      }
      extraCursor = dataEnd;
    }

    if (encryptedFlag || strongEncrypted || maskedDirectory || aesExtra) {
      throw const _ZipParseFailure(
        PixivMergeContentReason.zipEncrypted,
        'ZIP 条目已加密（传统加密或 AES），不尝试解密',
      );
    }

    var zip64Cursor = 0;
    if (uncompressedSize == 0xFFFFFFFF) {
      if (zip64Cursor >= zip64Values.length) {
        throw const _ZipParseFailure(
            PixivMergeContentReason.zipCorrupt, 'ZIP64 缺少 uncompressedSize');
      }
      uncompressedSize = zip64Values[zip64Cursor++];
    }
    if (compressedSize == 0xFFFFFFFF) {
      if (zip64Cursor >= zip64Values.length) {
        throw const _ZipParseFailure(
            PixivMergeContentReason.zipCorrupt, 'ZIP64 缺少 compressedSize');
      }
      compressedSize = zip64Values[zip64Cursor++];
    }
    if (localHeaderOffset == 0xFFFFFFFF) {
      if (zip64Cursor >= zip64Values.length) {
        throw const _ZipParseFailure(
            PixivMergeContentReason.zipCorrupt, 'ZIP64 缺少 localHeaderOffset');
      }
      localHeaderOffset = zip64Values[zip64Cursor++];
    }
    if (diskStart == 0xFFFF) {
      if (zip64Cursor >= zip64Values.length) {
        throw const _ZipParseFailure(
            PixivMergeContentReason.zipCorrupt, 'ZIP64 缺少 diskStart');
      }
      diskStart = zip64Values[zip64Cursor++].toSigned(64) & 0xFFFFFFFF;
    }
    if (uncompressedSize < 0 || compressedSize < 0 || localHeaderOffset < 0) {
      throw const _ZipParseFailure(
          PixivMergeContentReason.zipCorrupt, 'ZIP64 条目字段数值非法');
    }
    if (diskStart != 0) {
      throw const _ZipParseFailure(
        PixivMergeContentReason.zipUnsupportedEntry,
        '不支持多卷/分卷 ZIP 条目',
      );
    }

    final decodedName = _decodeZipName(rawName, flags);
    final unixType = (externalAttributes >> 16) & 0xF000;
    if (unixType == 0xA000) {
      throw const _ZipParseFailure(
        PixivMergeContentReason.zipUnsupportedEntry,
        'ZIP 含符号链接条目，不支持',
      );
    }
    if (unixType != 0 && unixType != 0x4000 && unixType != 0x8000) {
      throw const _ZipParseFailure(
        PixivMergeContentReason.zipUnsupportedEntry,
        'ZIP 含特殊 Unix 文件类型条目，不支持',
      );
    }
    final isDirectory = decodedName.endsWith('/') ||
        unixType == 0x4000 ||
        (externalAttributes & 0x10) != 0;

    if (method != 0 && method != 8) {
      // AES extra 里的 0x9901 记录了真实方法，但加密已在上方拒绝；这里的
      // method 是传统中央目录方法（0=stored，8=deflate）。
      throw _ZipParseFailure(
        PixivMergeContentReason.zipUnsupportedEntry,
        'ZIP 压缩方法 $method 不受支持',
      );
    }

    var normalized = decodedName;
    if (normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    _validateZipEntryPath(normalized);

    final lower = normalized.toLowerCase();
    if (!seenLowerPaths.add(lower)) {
      throw _ZipParseFailure(
        PixivMergeContentReason.zipDuplicateEntry,
        'ZIP 条目路径重复（含大小写不敏感冲突）：$normalized',
      );
    }

    if (isDirectory) {
      if (uncompressedSize != 0 || compressedSize != 0) {
        throw _ZipParseFailure(
          PixivMergeContentReason.zipCorrupt,
          'ZIP 目录条目不应带数据：$normalized',
        );
      }
      directories.add(PixivManifestEntry(
        path: normalized,
        size: 0,
        sha256: '',
        isDirectory: true,
      ));
      continue;
    }

    if (uncompressedSize > kMergeZipMaxEntryBytes) {
      throw _ZipParseFailure(
        PixivMergeContentReason.zipTooLarge,
        'ZIP 单条解压大小 $uncompressedSize 超过上限 $kMergeZipMaxEntryBytes',
      );
    }
    totalUncompressed += uncompressedSize;
    if (totalUncompressed > kMergeZipMaxTotalBytes) {
      throw const _ZipParseFailure(
        PixivMergeContentReason.zipTooLarge,
        'ZIP 全部条目解压总量超过上限',
      );
    }

    fileEntries.add(_ZipEntry(
      path: normalized,
      method: method,
      crc32: crc32,
      compressedSize: compressedSize,
      uncompressedSize: uncompressedSize,
      localHeaderOffset: localHeaderOffset,
      isDirectory: false,
    ));
  }

  if (position != cdEnd) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, 'ZIP 中央目录长度与声明不符');
  }
  if (fileEntries.isEmpty) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipEmpty, 'ZIP 没有文件条目');
  }
  return cdOffset;
}

/// ZIP 条目路径安全检查（最终 manifest 使用 `/` 分隔、无目录尾斜杠）。
void _validateZipEntryPath(String path) {
  if (path.isEmpty) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipUnsafeEntry, 'ZIP 条目路径为空');
  }
  if (path.startsWith('/')) {
    throw _ZipParseFailure(
        PixivMergeContentReason.zipUnsafeEntry, 'ZIP 条目是绝对路径：$path');
  }
  if (path.contains('\\')) {
    throw _ZipParseFailure(
        PixivMergeContentReason.zipUnsafeEntry, 'ZIP 条目路径含反斜杠：$path');
  }
  if (path.contains(':')) {
    throw _ZipParseFailure(
        PixivMergeContentReason.zipUnsafeEntry, 'ZIP 条目路径含盘符/冒号：$path');
  }
  for (final unit in path.codeUnits) {
    if (unit < 0x20 || unit == 0x7f) {
      throw const _ZipParseFailure(
          PixivMergeContentReason.zipUnsafeEntry, 'ZIP 条目路径含 NUL/控制字符');
    }
  }
  if (utf8.encode(path).length > kMergeZipMaxPathBytes) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipUnsafeEntry, 'ZIP 条目路径超过字节上限');
  }
  final segments = path.split('/');
  if (segments.length > kMergeZipMaxPathDepth) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipUnsafeEntry, 'ZIP 条目嵌套深度超过上限');
  }
  for (final segment in segments) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw _ZipParseFailure(
        PixivMergeContentReason.zipUnsafeEntry,
        'ZIP 条目路径含空段/. /..：$path',
      );
    }
  }
}

String _decodeZipName(Uint8List bytes, int flags) {
  final utf8Flag = (flags & 0x0800) != 0;
  if (utf8Flag) {
    try {
      return utf8.decode(bytes);
    } on FormatException {
      throw const _ZipParseFailure(
        PixivMergeContentReason.zipUnsafeEntry,
        'ZIP 条目名声明 UTF-8 但不是合法 UTF-8',
      );
    }
  }
  try {
    return utf8.decode(bytes);
  } on FormatException {
    // 非 UTF-8 标记的历史 ZIP 名（例如 CP932/GBK）无法可靠解码；以 latin1
    // 保字节映射只用于路径安全检查与等价比较（同字节相同名必然同路径），
    // 不做猜测式转码。控制字符/反斜杠等仍会被安全规则拒绝。
    return latin1.decode(bytes);
  }
}

class _Zip64Directory {
  const _Zip64Directory({
    required this.diskNumber,
    required this.cdDisk,
    required this.entriesOnDisk,
    required this.totalEntries,
    required this.cdSize,
    required this.cdOffset,
  });

  final int diskNumber;
  final int cdDisk;
  final int entriesOnDisk;
  final int totalEntries;
  final int cdSize;
  final int cdOffset;
}

Future<_Zip64Directory> _readZip64Directory(
  RandomAccessFile file,
  int fileLength,
  int eocdOffset,
) async {
  if (eocdOffset < 20) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, 'ZIP64 缺少定位器');
  }
  await file.setPosition(eocdOffset - 20);
  final locator = await file.read(20);
  if (locator.length != 20 || _u32(locator, 0) != 0x07064b50) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, 'ZIP64 定位器签名错误');
  }
  final diskWithEocd64 = _u32(locator, 4);
  final zip64EocdOffset = _u64(locator, 8);
  final totalDisks = _u32(locator, 16);
  if (diskWithEocd64 != 0 || totalDisks > 1) {
    throw const _ZipParseFailure(
      PixivMergeContentReason.zipUnsupportedEntry,
      '不支持多卷/分卷 ZIP',
    );
  }
  if (zip64EocdOffset < 0 ||
      zip64EocdOffset > fileLength ||
      fileLength - zip64EocdOffset < 56) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, 'ZIP64 EOCD 越界');
  }
  await file.setPosition(zip64EocdOffset);
  final eocd64 = await file.read(56);
  if (eocd64.length != 56 || _u32(eocd64, 0) != 0x06064b50) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, 'ZIP64 EOCD 签名错误');
  }
  if (_u64(eocd64, 4) < 44) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, 'ZIP64 EOCD 记录过短');
  }
  return _Zip64Directory(
    diskNumber: _u32(eocd64, 16),
    cdDisk: _u32(eocd64, 20),
    entriesOnDisk: _u64(eocd64, 24),
    totalEntries: _u64(eocd64, 32),
    cdSize: _u64(eocd64, 40),
    cdOffset: _u64(eocd64, 48),
  );
}

Future<String> _hashZipEntry(
  RandomAccessFile file,
  String archivePath,
  _ZipEntry entry,
  int centralDirectoryOffset,
) async {
  if (entry.localHeaderOffset < 0 ||
      entry.localHeaderOffset > centralDirectoryOffset ||
      centralDirectoryOffset - entry.localHeaderOffset < 30) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, 'ZIP 本地文件头越界');
  }
  await file.setPosition(entry.localHeaderOffset);
  final header = await file.read(30);
  if (header.length != 30 || _u32(header, 0) != 0x04034b50) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, 'ZIP 本地文件头签名错误');
  }
  final localFlags = _u16(header, 6);
  if ((localFlags & 0x0001) != 0 ||
      (localFlags & 0x0040) != 0 ||
      (localFlags & 0x2000) != 0) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipEncrypted, 'ZIP 本地文件头标记为加密');
  }
  final localMethod = _u16(header, 8);
  if (localMethod != entry.method) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, 'ZIP 本地/中央目录压缩方法不一致');
  }
  final nameLength = _u16(header, 26);
  final extraLength = _u16(header, 28);
  final dataStart = entry.localHeaderOffset + 30 + nameLength + extraLength;
  final dataEnd = dataStart + entry.compressedSize;
  final fileLength = await file.length();
  if (dataStart < 0 ||
      dataEnd < dataStart ||
      dataEnd > fileLength ||
      dataStart > centralDirectoryOffset ||
      entry.compressedSize > centralDirectoryOffset - dataStart ||
      dataEnd > centralDirectoryOffset) {
    throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt, 'ZIP 条目数据越界');
  }

  final sink = _Sha256DigestSink();
  final hasher = sha256.startChunkedConversion(sink);
  final crc = _ZipCrc32();
  var total = 0;

  void accept(List<int> chunk) {
    if (chunk.isEmpty) return;
    total += chunk.length;
    if (total > entry.uncompressedSize) {
      throw const _ZipParseFailure(
        PixivMergeContentReason.zipCorrupt,
        'ZIP 解压字节数超过声明大小',
      );
    }
    if (total > kMergeZipMaxEntryBytes) {
      throw const _ZipParseFailure(
        PixivMergeContentReason.zipTooLarge,
        'ZIP 解压字节超过合并上限',
      );
    }
    crc.add(chunk);
    hasher.add(chunk);
  }

  await file.setPosition(dataStart);
  var remaining = entry.compressedSize;
  try {
    if (entry.method == 0) {
      if (entry.compressedSize != entry.uncompressedSize) {
        throw const _ZipParseFailure(
            PixivMergeContentReason.zipCorrupt, 'ZIP stored 条目大小不一致');
      }
      while (remaining > 0) {
        final chunk = await file.read(
          remaining < kMergeContentReadChunkBytes
              ? remaining
              : kMergeContentReadChunkBytes,
        );
        if (chunk.isEmpty) {
          throw const _ZipParseFailure(
              PixivMergeContentReason.zipCorrupt, 'ZIP 条目数据被截断');
        }
        remaining -= chunk.length;
        accept(chunk);
      }
    } else {
      final inflater =
          ZLibDecoder(windowBits: 15, raw: true).startChunkedConversion(
        _CallbackSink<List<int>>(accept),
      );
      while (remaining > 0) {
        final chunk = await file.read(
          remaining < kMergeContentReadChunkBytes
              ? remaining
              : kMergeContentReadChunkBytes,
        );
        if (chunk.isEmpty) {
          throw const _ZipParseFailure(
              PixivMergeContentReason.zipCorrupt, 'ZIP 条目压缩数据被截断');
        }
        remaining -= chunk.length;
        inflater.add(chunk);
      }
      inflater.close();
    }
    hasher.close();
  } on _ZipParseFailure {
    rethrow;
  } on FileSystemException catch (error) {
    throw _ZipParseFailure(
      PixivMergeContentReason.zipReadFailed,
      'ZIP 条目读取失败：${error.message}',
      path: archivePath,
      cause: error,
    );
  } on FormatException catch (error) {
    throw _ZipParseFailure(
      PixivMergeContentReason.zipCorrupt,
      'ZIP deflate 流损坏：${error.message}',
      path: archivePath,
      cause: error,
    );
  } on ArgumentError catch (error) {
    throw _ZipParseFailure(
      PixivMergeContentReason.zipCorrupt,
      'ZIP deflate 流损坏：$error',
      path: archivePath,
      cause: error,
    );
  } catch (error) {
    throw _ZipParseFailure(
      PixivMergeContentReason.zipCorrupt,
      'ZIP 解压失败：$error',
      path: archivePath,
      cause: error,
    );
  }

  if (total != entry.uncompressedSize) {
    throw _ZipParseFailure(
      PixivMergeContentReason.zipCorrupt,
      'ZIP 条目声明 ${entry.uncompressedSize} 字节，实际解压 $total 字节',
      path: archivePath,
    );
  }
  if (crc.value != entry.crc32) {
    throw _ZipParseFailure(
      PixivMergeContentReason.zipCorrupt,
      'ZIP 条目 CRC32 不匹配',
      path: archivePath,
    );
  }
  final digest = sink.digest;
  if (digest == null) {
    throw _ZipParseFailure(
      PixivMergeContentReason.zipCorrupt,
      'ZIP 条目未产生摘要',
      path: archivePath,
    );
  }
  return digest.toString();
}

Future<({int size, String sha256})> _hashWholeFile(String path) async {
  final sink = _Sha256DigestSink();
  final hasher = sha256.startChunkedConversion(sink);
  var size = 0;
  try {
    await for (final chunk in File(path).openRead()) {
      size += chunk.length;
      hasher.add(chunk);
    }
    hasher.close();
  } on FileSystemException catch (error) {
    throw PixivMergeContentException(
      reason: PixivMergeContentReason.entityUnreadable,
      message: '文件无法读取：${error.message}',
      path: path,
      cause: error,
    );
  }
  final digest = sink.digest;
  if (digest == null) {
    throw PixivMergeContentException(
      reason: PixivMergeContentReason.entityUnreadable,
      message: '文件未产生摘要',
      path: path,
    );
  }
  return (size: size, sha256: digest.toString());
}

class _Sha256DigestSink implements Sink<Digest> {
  Digest? _digest;

  Digest? get digest => _digest;

  @override
  void add(Digest data) {
    _digest = data;
  }

  @override
  void close() {}
}

class _CallbackSink<T> implements Sink<T> {
  _CallbackSink(this._onData);

  final void Function(T value) _onData;

  @override
  void add(T data) => _onData(data);

  @override
  void close() {}
}

class _ZipCrc32 {
  int _crc = 0xffffffff;

  void add(List<int> data) {
    var crc = _crc;
    for (final byte in data) {
      crc = (_crcTable[(crc ^ byte) & 0xff] ^ (crc >> 8)) & 0xffffffff;
    }
    _crc = crc;
  }

  int get value => (_crc ^ 0xffffffff) & 0xffffffff;
}

final List<int> _crcTable = List<int>.generate(256, (value) {
  var crc = value;
  for (var bit = 0; bit < 8; bit++) {
    crc = (crc & 1) == 0 ? crc >> 1 : (crc >> 1) ^ 0xedb88320;
  }
  return crc & 0xffffffff;
});

List<PixivManifestEntry> _sortedEntries(Iterable<PixivManifestEntry> entries) {
  final list = entries.toList(growable: false);
  list.sort((a, b) => a.path.compareTo(b.path));
  return list;
}

String _canonicalJson(PixivForm form, Iterable<PixivManifestEntry> entries) {
  var sorted = _sortedEntries(entries);
  if (form == PixivForm.singleImage) {
    // 单图只按内容（长度+整文件 sha256）判等；不把外壳文件名混进内容语义。
    sorted = [...sorted]..sort((a, b) {
        final bySha = a.sha256.compareTo(b.sha256);
        if (bySha != 0) return bySha;
        final bySize = a.size.compareTo(b.size);
        if (bySize != 0) return bySize;
        return a.isDirectory == b.isDirectory ? 0 : (a.isDirectory ? 1 : -1);
      });
  }
  return jsonEncode(<String, Object?>{
    'v': kPixivEntityManifestSchemaVersion,
    'form': form.wire,
    'entries': [
      for (final entry in sorted)
        if (form == PixivForm.singleImage)
          <String, Object?>{
            'size': entry.size,
            'sha256': entry.sha256,
            'isDirectory': entry.isDirectory,
          }
        else
          entry.toJson(),
    ],
  });
}

String _canonicalDigest(PixivForm form, Iterable<PixivManifestEntry> entries) {
  return sha256.convert(utf8.encode(_canonicalJson(form, entries))).toString();
}

int? _readInt(Object? value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value.toString());
}

bool _isSha256Hex(String value) {
  if (value.length != 64) return false;
  for (final unit in value.codeUnits) {
    final isDigit = unit >= 0x30 && unit <= 0x39;
    final isLower = unit >= 0x61 && unit <= 0x66;
    final isUpper = unit >= 0x41 && unit <= 0x46;
    if (!isDigit && !isLower && !isUpper) return false;
  }
  return true;
}

int _u16(List<int> buffer, int offset) =>
    buffer[offset] | (buffer[offset + 1] << 8);

int _u32(List<int> buffer, int offset) =>
    buffer[offset] |
    (buffer[offset + 1] << 8) |
    (buffer[offset + 2] << 16) |
    (buffer[offset + 3] << 24);

int _u64(List<int> buffer, int offset) {
  final low = _u32(buffer, offset);
  final high = _u32(buffer, offset + 4);
  return low + high * 0x100000000;
}
