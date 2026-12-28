/// 磁力下载完成后的**解开入库**：把 torrent 落盘的散图 / zip 整理成与归档下载
/// 同款的平铺 `1.ext..N.ext`（+ 可选 `cover.<ext>`），供 `OnlineDownloadManager`
/// 走既有 `_upsertDownloadRecord` 入库。
///
/// ## 为什么要「递归扫描 + 有图直接用 / 无图才找 zip」
///
/// 79 对真实 EH 种子抽样 13 例：12 个是单文件 zip、1 个是散图文件夹。归档分支
/// 只认 zip，直接照抄会在散图种子上「下载成功却入库 0 页」。反过来，如果先找
/// zip，散图种子里的图片会被忽略；两种形态必须分流。
///
/// ## 为什么只认 4 种扩展名
///
/// 阅读器与页数统计只把 `.jpg/.jpeg/.png/.webp` 当页图
/// （`download.dart:825-832 _isImageFile`、`reading_data.dart:131-137`）。
/// `.gif/.avif/.bmp` 如果也落盘，会出现「导入成功但页数少 / 读不出」——这里
/// 明确跳过并记日志，扩格式另开主题。
///
/// ## 安全边界
///
/// - **zip 条目只按序号落盘**，绝不使用 entry 路径，天然免疫 `../` 路径穿越；
/// - 单文件 256 MiB / 合计 8 GiB 上限**两段式**校验（防 zip bomb，79 §4.6）：
///   ① **写盘前**按条目声明字节（`entry.size`）预检，超限一张都不写；
///   ② 写完后按**实际解压输出字节**复查（声明值可被伪造：写实际值大于声明值
///      的条目，或 4 GiB 以上的声明值本身不可靠）。任一段超限都抛 [StateError]。
///   只做 ① 会被「小声明大输出」绕过并写满磁盘，只做 ② 会被「大声明」在写出
///   全部内容后才拦下 —— 两段都要；
/// - `InputFileStream` 必须在 `finally` 里关闭（句柄不释放会让 Windows 删
///   临时目录失败）。
///
/// 本文件只依赖 `dart:` 与 `archive`，不 import Flutter / `app.dart`，保持可
/// 独立单测。
library;

import 'dart:developer' as developer;
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

/// 单个解压文件上限：256 MiB。
const int magnetImportSingleFileLimitBytes = 256 * 1024 * 1024;

/// 解压输出合计上限：8 GiB。
const int magnetImportTotalLimitBytes = 8 * 1024 * 1024 * 1024;

/// 导入结果。
class MagnetImportResult {
  const MagnetImportResult({required this.pageCount, this.coverFileName});

  /// 实际写入目标目录的页数（1-based 文件名 `1.ext..pageCount.ext`）。
  final int pageCount;

  /// 已写入 [sourceDir] 对应目标目录的封面文件名（`cover.jpg|cover.png|
  /// cover.webp`）；没有封面时为 null，由调用方决定是否补画廊封面。
  final String? coverFileName;
}

/// 源目录既没有可读页图、也没有可解出页图的 zip。
class MagnetImportEmptyException implements Exception {
  const MagnetImportEmptyException();

  @override
  String toString() => '磁力内容中未找到图片';
}

/// 导入过程中用户暂停/取消（或等网络）触发的可中断退出。
///
/// **抛出前已删除本次已写入的页文件**，不会留下 `1.*` 半成品。
class MagnetImportCancelled implements Exception {
  const MagnetImportCancelled();

  @override
  String toString() => '磁力导入已取消';
}

/// 解压输出超过上限。
///
/// 继承 [StateError]（既有契约：超限按 StateError 抛），保留独立类型只为让
/// 单测能精确断言「是不是因为超限失败」。
class MagnetImportLimitExceeded extends StateError {
  MagnetImportLimitExceeded(super.message);
}

final RegExp _pageFilePattern =
    RegExp(r'^\d+\.(?:jpe?g|png|webp)$', caseSensitive: false);
final RegExp _supportedImagePattern =
    RegExp(r'\.(?:jpe?g|png|webp)$', caseSensitive: false);
final RegExp _unsupportedImagePattern =
    RegExp(r'\.(?:gif|avif|bmp)$', caseSensitive: false);
final RegExp _zipPattern = RegExp(r'\.zip$', caseSensitive: false);
final RegExp _naturalSegmentPattern = RegExp(r'\d+|\D+');

void _log(String message) {
  // 纯 Dart 日志出口：不 import Flutter / LogManager，保证本文件可独立单测。
  developer.log('eh magnet $message', name: 'MagnetImport');
}

/// 把一个已下载完成的 torrent 目录整理进 [targetDir]。
///
/// 顺序（即执行顺序）：
/// 1. 递归扫描 [sourceDir]：只认 jpg/jpeg/png/webp；`cover.*` 记封面候选不计页；
/// 2. 有页 → 直接用；无页 → 递归找 `.zip`，按文件名**自然序**逐个流式解压到
///    `targetDir/.magnet_import_staging/<全局序号>.<ext>`（只认序号、免疫路径
///    穿越），再重扫 staging；
/// 3. 清理 [targetDir] 根下「纯数字主干 + 白名单扩展名」的旧页文件（上次失败/
///    取消的残留会造成页数错位）；
/// 4. 按自然序写 `1.ext..N.ext`，每张之前检查 [isCancelled]；
/// 5. 复制封面为 `cover.<ext>`（`.jpeg` 统一成 `.jpg`）。
///
/// [onProgress] 每写完一页回调一次，`done` 从 1 到 `total`。
Future<MagnetImportResult> importMagnetDownload({
  required Directory sourceDir,
  required Directory targetDir,
  required void Function(int done, int total) onProgress,
  required bool Function() isCancelled,
}) async {
  await targetDir.create(recursive: true);

  final source = await _scanImages(sourceDir);
  List<_PageFile> pages = source.pages;
  List<_CoverFile> covers = source.covers;

  Directory? staging;
  try {
    if (pages.isEmpty) {
      final zips = await _collectZips(sourceDir);
      if (zips.isNotEmpty) {
        staging = Directory(p.join(targetDir.path, '.magnet_import_staging'));
        if (await staging.exists()) {
          await staging.delete(recursive: true);
        }
        await staging.create(recursive: true);
        await _extractZips(zips: zips, staging: staging);

        final staged = await _scanImages(staging);
        pages = staged.pages;
        covers = staged.covers;
      }
    }

    if (pages.isEmpty) {
      throw const MagnetImportEmptyException();
    }

    // 上一次失败/取消留下的页文件会与本次页数错位，先清掉。
    await _removeStalePageFiles(targetDir);

    final written = <File>[];
    try {
      for (var i = 0; i < pages.length; i++) {
        if (isCancelled()) {
          await _deleteFilesQuietly(written);
          throw const MagnetImportCancelled();
        }
        final page = pages[i];
        final destination =
            File(p.join(targetDir.path, '${i + 1}${page.extension}'));
        if (!p.equals(
            p.normalize(page.file.path), p.normalize(destination.path))) {
          await page.file.copy(destination.path);
        }
        written.add(destination);
        onProgress(i + 1, pages.length);
      }
    } catch (_) {
      // 任何中途失败（取消 / IO）都不留半套页文件；下次重试从干净目录开始。
      await _deleteFilesQuietly(written);
      rethrow;
    }

    String? coverFileName;
    if (covers.isNotEmpty) {
      final cover = covers.first;
      final extension = cover.extension;
      final normalized = extension == '.jpeg' ? '.jpg' : extension;
      final destination = File(p.join(targetDir.path, 'cover$normalized'));
      if (!p.equals(
          p.normalize(cover.file.path), p.normalize(destination.path))) {
        await cover.file.copy(destination.path);
      }
      coverFileName = 'cover$normalized';
    }

    _log('imported pages=${pages.length} cover=${coverFileName ?? 'none'}');
    return MagnetImportResult(
      pageCount: pages.length,
      coverFileName: coverFileName,
    );
  } finally {
    if (staging != null) {
      await _deleteQuietly(staging);
    }
  }
}

/// 递归扫描结果：页图（自然序）+ 封面候选（自然序）。
class _ScanResult {
  _ScanResult(this.pages, this.covers);

  final List<_PageFile> pages;
  final List<_CoverFile> covers;
}

class _PageFile {
  _PageFile(this.file, this.extension);

  final File file;
  final String extension;
}

class _CoverFile {
  _CoverFile(this.file, this.extension);

  final File file;
  final String extension;
}

Future<_ScanResult> _scanImages(Directory root) async {
  if (!await root.exists()) {
    return _ScanResult(const [], const []);
  }
  final pages = <_PageFile>[];
  final covers = <_CoverFile>[];
  final pagePaths = <String, String>{}; // file path -> extension
  final coverPaths = <String, String>{};

  await for (final entity in root.list(recursive: true, followLinks: false)) {
    if (entity is! File) continue;
    final name = p.basename(entity.path);
    final lower = name.toLowerCase();
    if (!_supportedImagePattern.hasMatch(lower)) {
      if (_unsupportedImagePattern.hasMatch(lower)) {
        _log('skipped unsupported image: $name');
      }
      continue;
    }
    final extension = _extensionOf(lower);
    final stem = lower.substring(0, lower.length - extension.length);
    if (stem == 'cover') {
      coverPaths[entity.path] = extension;
    } else {
      pagePaths[entity.path] = extension;
    }
  }

  final sortedPagePaths = pagePaths.keys.toList()
    ..sort((a, b) => _naturalCompare(
        p.relative(a, from: root.path), p.relative(b, from: root.path)));
  for (final path in sortedPagePaths) {
    pages.add(_PageFile(File(path), pagePaths[path]!));
  }

  final sortedCoverPaths = coverPaths.keys.toList()
    ..sort((a, b) => _naturalCompare(
        p.relative(a, from: root.path), p.relative(b, from: root.path)));
  for (final path in sortedCoverPaths) {
    covers.add(_CoverFile(File(path), coverPaths[path]!));
  }

  return _ScanResult(pages, covers);
}

Future<List<File>> _collectZips(Directory root) async {
  if (!await root.exists()) return const [];
  final zips = <File>[];
  await for (final entity in root.list(recursive: true, followLinks: false)) {
    if (entity is File && _zipPattern.hasMatch(entity.path)) {
      zips.add(entity);
    }
  }
  zips.sort((a, b) => _naturalCompare(p.relative(a.path, from: root.path),
      p.relative(b.path, from: root.path)));
  return zips;
}

/// 按自然序逐个 zip 流式解压。
///
/// **只用序号命名**：`staging/<全局序号>.<ext>`，条目的目录部分完全不参与
/// 落盘，`../../escape.png` 也只会写成 `staging/<n>.png`。
///
/// **超限即整包放弃**（79 §4.6「超限抛错并清理」）：任一条目声明值或实际输出
/// 超出上限，直接抛出，调用方删掉整个 staging。不会出现「截断到上限」的半套
/// 页 —— 那会让用户拿到一个页数残缺却显示「下载完成」的作品。
Future<void> _extractZips({
  required List<File> zips,
  required Directory staging,
}) async {
  var nextIndex = 0;
  var totalBytes = 0;
  var coverWritten = false;
  final capturedKeys = <String>{};

  for (final zip in zips) {
    InputFileStream? input;
    try {
      input = InputFileStream(zip.path);
      final archive = ZipDecoder().decodeStream(input);
      final entries = <ArchiveFile>[];
      for (final entry in archive.files) {
        if (!entry.isFile) continue;
        final name = _entryFileName(entry.name);
        final lower = name.toLowerCase();
        if (!_supportedImagePattern.hasMatch(lower)) {
          if (_unsupportedImagePattern.hasMatch(lower)) {
            _log('skipped unsupported image: $name');
          }
          continue;
        }
        entries.add(entry);
      }
      entries.sort((a, b) => _naturalCompare(a.name, b.name));

      for (final entry in entries) {
        final lower = _entryFileName(entry.name).toLowerCase();
        final extension = _extensionOf(lower);
        final stem = _entryStem(entry.name);
        // 完整相对路径（小写）：防止 `a/1.jpg` 与 `b/1.jpg` 这类同 basename
        // 条目在后一条写完后把前一条覆盖掉。
        final key = _entryRelativeKey(entry.name);
        final isCover = stem == 'cover';

        // ① 写盘前预检声明值：超限在写盘前抛出，磁盘上不会有超限内容。
        debugCheckZipEntrySize(entry.size, totalBytes);

        if (isCover && coverWritten) continue;
        if (!isCover && capturedKeys.contains(key)) continue;
        final fileName = isCover ? 'cover$extension' : '${nextIndex + 1}$extension';
        // 序号只在本条成功写盘后前进（nextIndex 自增在写盘之后）。
        final destination = File(p.join(staging.path, fileName));
        final size = await _writeEntry(entry, destination);

        // ② 写后复查实际输出字节（声明值可被伪造）。
        totalBytes += size;
        _checkLimits(size, totalBytes);

        if (isCover) {
          coverWritten = true;
        } else {
          capturedKeys.add(key);
          nextIndex++;
        }
      }
    } on ArchiveException catch (error) {
      throw StateError('磁力压缩包损坏或格式不支持：${p.basename(zip.path)}（$error）');
    } finally {
      await input?.close();
    }
  }
}

/// 把单个 zip 条目流式解压到 [destination]，返回实际输出字节数。
Future<int> _writeEntry(ArchiveFile entry, File destination) async {
  final output = OutputFileStream(destination.path);
  try {
    entry.writeContent(output);
  } finally {
    await output.close();
  }
  return destination.length();
}

void _checkLimits(int singleFileBytes, int totalBytes) {
  if (singleFileBytes > magnetImportSingleFileLimitBytes) {
    throw MagnetImportLimitExceeded(
        '磁力内容超出解压上限（单文件 $singleFileBytes 字节）');
  }
  if (totalBytes > magnetImportTotalLimitBytes) {
    throw MagnetImportLimitExceeded('磁力内容超出解压上限（合计 $totalBytes 字节）');
  }
}

/// **写盘前**的 zip 条目大小预检（防 zip bomb，79 §4.6）。
///
/// [declaredSize] 是 zip 头里该条目的声明字节数，[totalSoFar] 是此前**已写入**
/// 的合计字节。超限抛 [MagnetImportLimitExceeded]（`StateError` 子类），调用方
/// 在 `_writeEntry` **之前**调用，因此「超限在写盘前抛出」这件事可以被单测直接
/// 断言 —— 不需要真的生成一个超限文件。
///
/// 只判「声明值是否已经越界」，不做累加：`totalSoFar` 传给下一段的输出字节复查
/// 前，本条目尚未写盘，把 `declaredSize` 加进去会与写后的实际值重复计算，而伪造
/// 「声明小于实际」的条目本来就要靠写后 `_checkLimits` 复查兜住。
@visibleForTesting
void debugCheckZipEntrySize(int declaredSize, int totalSoFar) {
  if (declaredSize < 0) {
    // 负数声明只可能来自损坏 / 恶意 zip：绝不能当成 0 放行。
    throw MagnetImportLimitExceeded('磁力压缩包声明了非法条目大小（$declaredSize 字节）');
  }
  if (declaredSize > magnetImportSingleFileLimitBytes) {
    throw MagnetImportLimitExceeded(
        '磁力内容超出解压上限（单文件声明 $declaredSize 字节）');
  }
  // 本条目尚未写入：`totalSoFar + declaredSize` 即「写完这一条后的最坏合计」。
  // 用减法比较，避免大声明值相加溢出。
  if (declaredSize >
      magnetImportTotalLimitBytes -
          (totalSoFar > magnetImportTotalLimitBytes
              ? magnetImportTotalLimitBytes
              : totalSoFar)) {
    throw MagnetImportLimitExceeded(
        '磁力内容超出解压上限（合计声明 $totalSoFar + $declaredSize 字节）');
  }
}

/// 删除目标目录根下旧页文件；不碰 `cover.*` 与其他文件。
Future<void> _removeStalePageFiles(Directory targetDir) async {
  if (!await targetDir.exists()) return;
  await for (final entity in targetDir.list(followLinks: false)) {
    if (entity is! File) continue;
    final name = p.basename(entity.path);
    if (_pageFilePattern.hasMatch(name)) {
      await _deleteQuietly(entity);
    }
  }
}

Future<void> _deleteFilesQuietly(Iterable<File> files) async {
  for (final file in files) {
    await _deleteQuietly(file);
  }
}

Future<void> _deleteQuietly(FileSystemEntity entity) async {
  try {
    if (await entity.exists()) {
      await entity.delete(recursive: true);
    }
  } catch (_) {
    // 清理是尽力而为：删除失败不能盖住真正的导入错误。
  }
}

String _entryFileName(String entryName) {
  final normalized = entryName.replaceAll('\\', '/');
  final parts = normalized.split('/');
  return parts.isEmpty ? normalized : parts.last;
}

/// 条目 basename 去掉扩展名后的小写主干（`cover.JPG` → `cover`）。
///
/// 只看 basename 而不是完整路径：既有语义是「任意目录下的 `cover.*` 都是封面
/// 候选」，沿用以免改变页数口径。
String _entryStem(String entryName) {
  final lower = _entryFileName(entryName).toLowerCase();
  final extension = _extensionOf(lower);
  return extension.isEmpty ? lower : lower.substring(0, lower.length - extension.length);
}

/// 条目完整相对路径的小写归一化键：只用于**去重**，从不参与落盘路径。
///
/// 主要挡两种真实情况：① 一个 zip 里 `a/1.jpg` 与 `b/1.jpg`（都按序号落盘会互相
/// 覆盖，导致页数凭空少一张）；② 不同 zip 之间完全相同的相对路径（既有语义是
/// 「后覆盖同名」，这里改成跳过重复，结果页数一致但不多写一次盘）。
String _entryRelativeKey(String entryName) =>
    entryName.replaceAll('\\', '/').toLowerCase();

String _extensionOf(String lowerName) {
  final dot = lowerName.lastIndexOf('.');
  return dot < 0 ? '' : lowerName.substring(dot);
}

/// 自然序比较：`\d+|\D+` 切段，数字段按 int 值比，其余段 compareTo；
/// 完全相等时按整名兜底（保证排序稳定、`2.jpg < 10.jpg`）。
int _naturalCompare(String a, String b) {
  final left = _naturalSegmentPattern
      .allMatches(a.toLowerCase())
      .map((match) => match.group(0)!)
      .toList();
  final right = _naturalSegmentPattern
      .allMatches(b.toLowerCase())
      .map((match) => match.group(0)!)
      .toList();
  final length = left.length < right.length ? left.length : right.length;
  for (var i = 0; i < length; i++) {
    final l = left[i];
    final r = right[i];
    final lNumber = int.tryParse(l);
    final rNumber = int.tryParse(r);
    int result;
    if (lNumber != null && rNumber != null) {
      result = lNumber.compareTo(rNumber);
    } else {
      result = l.compareTo(r);
    }
    if (result != 0) return result;
  }
  if (left.length != right.length) {
    return left.length.compareTo(right.length);
  }
  return a.compareTo(b);
}
