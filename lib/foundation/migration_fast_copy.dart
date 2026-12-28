/// 文件级复制快路径：直译 TwinTrack 的 `TransferEngine._runQueue` +
/// `CopyWorker._write` 结构。
///
/// 与条目级 `_copyThenCleanUp` 的区别：
/// - **只扫描一次**，把源树摊平成 `dirs` + `files` 队列；
/// - 4 个 worker 共享索引取文件，**直接写最终名**，没有 staging / 目录 rename；
/// - 单文件走 [copyFileTo]（长度 + 写入量双判），失败只记当前文件；
/// - 取消/失败时从不删源。删源由迁移层的 cleanup 负责，且只在
///   [FastCopyResult.isSuccess] 后才会发生。
///
/// 生产由独立 Dart isolate 执行扫描、建目录与复制，调用 isolate 只接收
/// 节流快照、转发取消。单文件内核与缓冲区全部留在执行 isolate 内。
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import 'copy_kernel.dart';

part 'migration_fast_copy_isolate.dart';
part 'migration_fast_copy_queue.dart';

/// 本地模式只用于需要闭包/IOOverrides 的诊断，生产默认使用后台模式。
enum FastCopyExecutionMode { backgroundIsolate, currentIsolate }

/// 显式控制诊断运行方式；null 按 [runFastCopy] 的兼容规则选择。
@visibleForTesting
FastCopyExecutionMode? debugFastCopyExecutionModeOverride;

/// 最近一次实际选择的路径；本地 seam 测试不能当作后台路径的覆盖证据。
@visibleForTesting
FastCopyExecutionMode? debugFastCopyLastExecutionMode;

/// 文件级 worker 数：TwinTrack `TransferController` 的 4 worker。
const int kFastCopyWorkerCount = 4;

/// 快路径 worker 数上界（与条目级并发上限一致）。
const int kFastCopyWorkerCountMax = 8;

/// 快路径进度上报的最小间隔（毫秒）。
///
/// P13：与 [MigrationTaskController.kUiCoalesceMsDefault] 对齐。旧实现是
/// **每完成一个文件就 report 一次**（5,773 次），每次 report 都要构造
/// `DownloadMigrationProgress`、算速度/ETA、再进壳的合并定时器。P11 的
/// `PICA_REPORT_PROBE` 已证明这些算术本身约 1 秒；到 UI 层再每帧 build 一次
/// 才是大头。这里先在写入侧把「每文件」降为「每 50 ms」，壳的 50 ms 定时器
/// 继续兜底合并；两次上报之间只更新本地累计值，不构造对象、不 notify。
const int kFastCopyProgressIntervalMs = 50;

/// 大文件在两次时间片之间按该字节数上报一次进度。
///
/// 仅在调用方显式关闭时间片（`progressIntervalMs <= 0`）时作为旧行为使用；
/// 生产默认 50 ms 时间片已经比 4 MiB 更细，不需要再按字节触发。
const int kFastCopyProgressStepBytes = 4 * 1024 * 1024;

/// 快路径分项探针：只在 `--dart-define=PICA_FAST_PROBE=1` 时采集与输出。
///
/// 编译期常量关闭时，所有 `if (kFastProbeEnabled)` 分支被 tree-shake，
/// 生产构建零计时开销、零额外对象。
const bool kFastProbeEnabled =
    String.fromEnvironment('PICA_FAST_PROBE', defaultValue: '') == '1';

/// 构建期 worker 覆盖：`--dart-define=PICA_FAST_WORKERS=<1..8>`。
const String _kFastCopyWorkersBuildDefine =
    String.fromEnvironment('PICA_FAST_WORKERS', defaultValue: '');

/// 构建期写切片覆盖：`--dart-define=PICA_FAST_WRITE_CHUNK=<字节>`。
const String _kFastCopyWriteChunkBuildDefine =
    String.fromEnvironment('PICA_FAST_WRITE_CHUNK', defaultValue: '');

/// 单测/台架 seam：非 0 时覆盖构建期值（生产不写）。
@visibleForTesting
int debugFastCopyWorkersOverride = 0;

/// 单测/台架 seam：非 0 时覆盖构建期值（生产不写）。
@visibleForTesting
int debugFastCopyWriteChunkOverride = 0;

/// 解析 `PICA_FAST_WORKERS`：只接受 1..8，其余一律返回 0（= 未覆盖）。
///
/// 与 093 的并发解析同口径：`99` / `abc` / `0x4` 都回落默认，而不是 clamp
/// 成一个“看起来有效”的档位，否则一次写错的实验会被记成真实数据。
@visibleForTesting
int debugParseFastCopyWorkersDefine(String? raw) {
  final text = (raw ?? '').trim();
  if (text.isEmpty || !RegExp(r'^[0-9]+$').hasMatch(text)) return 0;
  final value = int.tryParse(text);
  if (value == null || value < 1 || value > kFastCopyWorkerCountMax) {
    return 0;
  }
  return value;
}

/// 本次构建生效的 worker 数：单测 seam > 构建期 define > 默认 4。
int effectiveFastCopyWorkers() {
  if (debugFastCopyWorkersOverride >= 1) {
    return debugFastCopyWorkersOverride
        .clamp(1, kFastCopyWorkerCountMax)
        .toInt();
  }
  final parsed = debugParseFastCopyWorkersDefine(_kFastCopyWorkersBuildDefine);
  return parsed > 0 ? parsed : kFastCopyWorkerCount;
}

/// 解析 `PICA_FAST_WRITE_CHUNK`：只接受 4 KiB..512 KiB，其余返回 0。
///
/// 上界取读块 512 KiB：更大的切片在 `copyFileTo` 里也只会被一次 read 截短，
/// 没有意义；下界 4 KiB 避免把一次写拆成过碎的 FUSE 请求。
@visibleForTesting
int debugParseFastCopyWriteChunkDefine(String? raw) {
  final text = (raw ?? '').trim();
  if (text.isEmpty || !RegExp(r'^[0-9]+$').hasMatch(text)) return 0;
  final value = int.tryParse(text);
  if (value == null || value < 4 * 1024 || value > 512 * 1024) {
    return 0;
  }
  return value;
}

/// 本次构建生效的写切片：单测 seam > 构建期 define > 内核默认 128 KiB。
int effectiveFastCopyWriteChunkBytes() {
  if (debugFastCopyWriteChunkOverride >= 4 * 1024) {
    return debugFastCopyWriteChunkOverride.clamp(4 * 1024, 512 * 1024).toInt();
  }
  final parsed =
      debugParseFastCopyWriteChunkDefine(_kFastCopyWriteChunkBuildDefine);
  return parsed > 0 ? parsed : kCopyKernelWriteChunkBytes;
}

/// 日志后缀：仅非默认配置时非空，生产默认日志逐字不变。
String get fastCopyConfigSuffix {
  final buffer = StringBuffer();
  final workers = effectiveFastCopyWorkers();
  if (workers != kFastCopyWorkerCount) {
    buffer.write(' fastWorkers=$workers');
  }
  final chunk = effectiveFastCopyWriteChunkBytes();
  if (chunk != kCopyKernelWriteChunkBytes) {
    buffer.write(' fastChunk=$chunk');
  }
  return buffer.toString();
}

/// 快路径分项累计器。**全部是 4 个 worker 的累加和，不是墙钟**。
class FastCopyProbe {
  int scanUs = 0;
  int mkdirUs = 0;
  int workerUs = 0;
  int wallUs = 0;
  int openInUs = 0;
  int openInCalls = 0;
  int openUs = 0;
  int openCalls = 0;
  int readUs = 0;
  int readCalls = 0;
  int writeUs = 0;
  int writeCalls = 0;
  int fstatUs = 0;
  int fstatCalls = 0;

  /// 源句柄 fstat（`detectSourceGrowth` 的复核）。**不进 `suffix`**：
  /// `fstat=` 一直是"写句柄 fstat"，混进去会让历史日志失去可比性；
  /// 这一项只在台架/单测里读。
  int sourceFstatUs = 0;
  int sourceFstatCalls = 0;
  int closeUs = 0;
  int closeCalls = 0;
  int onBytesUs = 0;
  int onBytesCalls = 0;
  int reportUs = 0;
  int reportCalls = 0;
  int files = 0;
  int bytes = 0;

  /// 本次是否复用了入口预扫清单（true = scan 段应当接近 0）。
  bool planReused = false;

  void _copyFrom(FastCopyProbe other) {
    scanUs = other.scanUs;
    mkdirUs = other.mkdirUs;
    workerUs = other.workerUs;
    wallUs = other.wallUs;
    openInUs = other.openInUs;
    openInCalls = other.openInCalls;
    openUs = other.openUs;
    openCalls = other.openCalls;
    readUs = other.readUs;
    readCalls = other.readCalls;
    writeUs = other.writeUs;
    writeCalls = other.writeCalls;
    fstatUs = other.fstatUs;
    fstatCalls = other.fstatCalls;
    sourceFstatUs = other.sourceFstatUs;
    sourceFstatCalls = other.sourceFstatCalls;
    closeUs = other.closeUs;
    closeCalls = other.closeCalls;
    onBytesUs = other.onBytesUs;
    onBytesCalls = other.onBytesCalls;
    reportUs = other.reportUs;
    reportCalls = other.reportCalls;
    files = other.files;
    bytes = other.bytes;
    planReused = other.planReused;
  }

  void addKernel(CopyKernelMetrics metrics) {
    openInUs += metrics.openInUs;
    openInCalls += metrics.openInCalls;
    openUs += metrics.openUs;
    openCalls += metrics.openCalls;
    readUs += metrics.readUs;
    readCalls += metrics.readCalls;
    writeUs += metrics.writeUs;
    writeCalls += metrics.writeCalls;
    fstatUs += metrics.fstatUs;
    fstatCalls += metrics.fstatCalls;
    sourceFstatUs += metrics.sourceFstatUs;
    sourceFstatCalls += metrics.sourceFstatCalls;
    closeUs += metrics.closeUs;
    closeCalls += metrics.closeCalls;
    onBytesUs += metrics.onBytesUs;
    onBytesCalls += metrics.onBytesCalls;
  }

  void reset() {
    scanUs = 0;
    mkdirUs = 0;
    workerUs = 0;
    wallUs = 0;
    openInUs = 0;
    openInCalls = 0;
    openUs = 0;
    openCalls = 0;
    readUs = 0;
    readCalls = 0;
    writeUs = 0;
    writeCalls = 0;
    fstatUs = 0;
    fstatCalls = 0;
    sourceFstatUs = 0;
    sourceFstatCalls = 0;
    closeUs = 0;
    closeCalls = 0;
    onBytesUs = 0;
    onBytesCalls = 0;
    reportUs = 0;
    reportCalls = 0;
    files = 0;
    bytes = 0;
    planReused = false;
  }

  String get suffix {
    if (!kFastProbeEnabled || files == 0) return '';
    String ms(int us) => '${us ~/ 1000}ms';
    return ' fastProbe(files=$files bytes=$bytes '
        'plan=${planReused ? 'reused' : 'scan'} '
        'scan=${ms(scanUs)} mkdir=${ms(mkdirUs)} '
        'workers=${ms(workerUs)} wall=${ms(wallUs)} '
        'openIn=${ms(openInUs)}/$openInCalls '
        'openOut=${ms(openUs)}/$openCalls '
        'read=${ms(readUs)}/$readCalls '
        'write=${ms(writeUs)}/$writeCalls '
        'fstat=${ms(fstatUs)}/$fstatCalls '
        'sourceFstat=${ms(sourceFstatUs)}/$sourceFstatCalls '
        'close=${ms(closeUs)}/$closeCalls '
        'onBytes=${ms(onBytesUs)}/$onBytesCalls '
        'report=${ms(reportUs)}/$reportCalls)';
  }
}

/// 生产探针实例：迁移结束行读取它拼日志。
final FastCopyProbe fastCopyProbe = FastCopyProbe();

/// 单测/台架：清零（生产由 controller 每轮开始时调）。
@visibleForTesting
void debugResetFastCopyProbe() => fastCopyProbe.reset();

/// 目标根里允许存在的迁移自身文件（不是漫画内容）。
///
/// `.nomedia` 由控制器在复制前写；`download.db` 由 seed 单独复制；`-wal/-shm/
/// -journal` 是库的辅助文件，绝不能当漫画搬走。`bak-*` / `.part` 是 seed 的
/// 备份与半成品，同样不属于内容。
bool isFastCopyMetaName(String name) =>
    name == '.nomedia' ||
    name == 'download.db' ||
    name == 'download.db-wal' ||
    name == 'download.db-shm' ||
    name == 'download.db-journal' ||
    name == 'download.db.part' ||
    name.startsWith('download.db.bak-');

/// 调用方已经遍历过源树时，把清单以**绝对路径**交给快路径。
///
/// 存在的理由：迁移入口在任何删除之前本来就要扫一遍源树（算总量 + LPT 排序 +
/// 给条目级 worker 复用 sizes），而快路径默认**又**扫一遍（[_scan]：目录遍历
/// + 每文件一次 `statSync`）。把入口的结果交进来，快路径只做纯内存归类
/// （过滤 / 排序 / 汇总），省掉第二趟遍历与第二遍 stat。
///
/// **只含文件与目录，不含链接**：链接由入口预扫当场抛
/// `FileSystemException('目录内含链接，不能迁移')`，调用方据此**不传**清单、
/// 回退到快路径自己的 [_scan]（它会在同一位置抛同样的错，语义不变）。
class FastCopyKnownTree {
  const FastCopyKnownTree({
    required this.fileSizes,
    required this.directories,
  });

  /// 文件绝对路径 -> 字节数（入口预扫 `statSync` 的结果）。
  final Map<String, int> fileSizes;

  /// 目录绝对路径（**含空目录**）；顺序不敏感，组装 plan 时会重排。
  final List<String> directories;
}

/// 目标根是否是「全新迁移」：不存在，或只含 [isFastCopyMetaName] 白名单。
///
/// 这里不能直接写 `Directory(target).list().isEmpty`：真实流程中控制器会先
/// 写 `.nomedia`、seed 会先放 `download.db`，字面空目录在生产里永远不成立。
/// 只要没有任何用户内容，就等价于「空目标」，且冲突隔离逻辑仍然安全
/// （有任意其它条目时直接回退条目级路径）。
Future<bool> isFastCopyTargetFresh(String targetRoot) async {
  final dir = Directory(targetRoot);
  final type = await FileSystemEntity.type(targetRoot, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    return true;
  }
  if (type != FileSystemEntityType.directory) {
    return false;
  }
  try {
    await for (final entity in dir.list(followLinks: false)) {
      if (isFastCopyMetaName(p.basename(entity.path))) {
        continue;
      }
      return false;
    }
    return true;
  } catch (_) {
    // 读不到目标就不能证明它干净，交给条目级路径报错/处理。
    return false;
  }
}

/// 单个文件的进度快照。
class FastCopyProgress {
  const FastCopyProgress({
    required this.doneFiles,
    required this.totalFiles,
    required this.doneBytes,
    required this.totalBytes,
    required this.currentRel,
    this.currentFileBytes = 0,
    this.currentFileTotalBytes = 0,
    this.isFileComplete = false,
  });

  /// 已成功完成的文件数。
  final int doneFiles;

  /// 扫描得到的文件总数。
  final int totalFiles;

  /// 已完成文件的写入字节数（**不含**在飞文件）。
  final int doneBytes;

  /// 扫描得到的源文件总字节数。
  final int totalBytes;

  /// 当前文件相对源根的路径。
  final String currentRel;

  /// 当前文件已写字节（仅用于适配层的在飞进度）。
  final int currentFileBytes;

  /// 当前文件扫描大小（仅用于适配层的在飞进度）。
  final int currentFileTotalBytes;

  /// 本帧是否是一个文件的**完成**帧（不是文件内 onBytes）。
  ///
  /// 适配层据此避免完成帧重复计数：完成帧的 `doneBytes` 已包含当前文件，
  /// 若再把 `currentFileBytes` 当作在飞字节，`processedBytes + currentEntryBytes`
  /// 会翻倍，P8 的「剩余字节」会提前显示 0。
  final bool isFileComplete;
}

/// 文件级快路径的结果。
class FastCopyResult {
  const FastCopyResult({
    required this.files,
    required this.bytes,
    required this.failures,
    required this.cancelled,
    required this.totalFiles,
    required this.totalBytes,
    required this.completedEntries,
    required this.failedEntries,
    this.planReused = false,
    this.directoriesSpread = false,
    this.executionMode = FastCopyExecutionMode.currentIsolate,
  });

  /// 成功复制的文件数。
  final int files;

  /// 成功写出的字节数。
  final int bytes;

  /// 人类可读失败项，形如 `相对路径: 原因`。
  final List<String> failures;

  /// 是否因 [shouldStop] 提前退出（已写文件保留，源未删）。
  final bool cancelled;

  final int totalFiles;
  final int totalBytes;

  /// 完整复制完的**顶层条目名**（相对路径第一段）。用于迁移层统计
  /// `movedEntries` / `cleanupPendingNames`，也用于失败时只把真正完整的条目
  /// 留给下一轮清理。
  final Set<String> completedEntries;

  /// 至少有一个文件失败的顶层条目名。
  final Set<String> failedEntries;

  /// 本次是否复用了调用方给的清单（true = **没有**自己遍历源树、没有自己 stat）。
  ///
  /// 只用于诊断与测试：它证明「入口预扫那一趟没白跑」，也用来在真机上区分
  /// 「省掉了第二趟」和「回退到自己扫」两种历史。
  final bool planReused;

  /// The queue mode actually used, including the single-worker flat fallback.
  final bool directoriesSpread;

  /// 执行层返回的事实，便于测试区分后台生产路径与本地注入路径。
  final FastCopyExecutionMode executionMode;

  /// 只有全部文件成功、未取消才算成功。
  ///
  /// 比 `failures.isEmpty && !cancelled` 多一条 `files == totalFiles`：防止未来
  /// 队列实现漏跑文件却因为失败列表为空而误删源。
  bool get isSuccess => !cancelled && failures.isEmpty && files == totalFiles;
}

/// 测试注入：指定相对路径的文件复制必失败。
@visibleForTesting
bool Function(String relativePath)? debugFastCopyFileFails;

/// 测试探针：`runFastCopy` 被调用的累计次数。
///
/// 存在的理由：`copyDirectoryContents`（「复制到本应用」）在接入快路径之前
/// **一次都不会调用** [runFastCopy]，日志里也就没有「快速复制完成」那一行。
/// 接入之后，从同一条入口跑一次这个计数必须正好 +1 —— 单测直接断言它，
/// 不依赖日志级别/日志开关。生产不读它。
@visibleForTesting
int debugFastCopyInvocationCount = 0;

/// 测试探针：是否统计「同时在飞的文件复制数」。
///
/// 默认 false：生产每个文件只多一次布尔判断，不计时、不记账。
/// 条目级路径与快路径共用同一对 [debugFileCopyEnter] / [debugFileCopyLeave]，
/// 所以两条路径量的是同一个单位（**文件**，不是条目）。
@visibleForTesting
bool debugTrackFileCopyInFlight = false;

/// 当前在飞的文件复制数（只在 [debugTrackFileCopyInFlight] 为真时维护）。
@visibleForTesting
int debugFileCopyInFlight = 0;

/// 本次观测到的最大在飞文件复制数。
///
/// 期望值：条目级串行路径恒为 1；快路径 4 worker 时 > 1。
@visibleForTesting
int debugFileCopyMaxInFlight = 0;

/// 清零在飞计数（连同峰值）。
@visibleForTesting
void debugResetFileCopyInFlight() {
  debugFileCopyInFlight = 0;
  debugFileCopyMaxInFlight = 0;
}

/// 一次文件复制开始：记账（仅当 [debugTrackFileCopyInFlight] 为真）。
///
/// 不标 `@visibleForTesting`：`download_directory_migration.dart`（另一个
/// library）的生产路径也要调用它，才能让两条路径共用同一份计数。
void debugFileCopyEnter() {
  if (!debugTrackFileCopyInFlight) return;
  debugFileCopyInFlight++;
  if (debugFileCopyInFlight > debugFileCopyMaxInFlight) {
    debugFileCopyMaxInFlight = debugFileCopyInFlight;
  }
}

/// 一次文件复制结束：退账。与 [debugFileCopyEnter] 必须成对。
void debugFileCopyLeave() {
  if (!debugTrackFileCopyInFlight) return;
  if (debugFileCopyInFlight > 0) debugFileCopyInFlight--;
}

/// 单测/台架 seam：给每个文件的 `copyFileTo` 注入读探针（默认 null = 直接
/// `readInto`）。
///
/// 存在的理由：`IOOverrides` 拦不到 `RandomAccessFile.readInto`，"每文件读了
/// 几次"没有别的地方可数。探针在**真实读**外面套一层计数，不改读取路径本身，
/// 所以数出来的就是生产那一串 syscall 的次数。
@visibleForTesting
CopyKernelReadProbe? debugFastCopyReadProbe;

/// 单次扫描产物。
class _FastCopyPlan {
  _FastCopyPlan({
    required this.dirs,
    required this.files,
    required this.totalBytes,
    required this.topLevels,
    required this.entryFileTotals,
  });

  final List<String> dirs;
  final List<_FastCopyFile> files;
  final int totalBytes;
  final Set<String> topLevels;
  final Map<String, int> entryFileTotals;
}

class _FastCopyFile {
  const _FastCopyFile(this.rel, this.size);

  final String rel;
  final int size;
}

String _topOf(String rel) => p.split(rel).first;

/// 目标根在源树内部时返回「通往目标的顶层分支名」，否则 `null`。
///
/// 该分支整棵跳过：不跳会复制出一个自嵌套目标（与条目级 `_isOnPathToTarget`
/// 同语义）。
String? _targetBranchOf(String source, String target) {
  if (!p.isWithin(source, target)) return null;
  return p.split(p.relative(target, from: source)).first;
}

/// 根级控制文件（`.nomedia` / `download.db*`）不是迁移内容。
///
/// 只排除**根级**；漫画目录里同名的文件属于内容，不能静默丢。
bool _isRootMetaRel(String rel) =>
    p.dirname(rel) == '.' && isFastCopyMetaName(p.basename(rel));

/// [rel] 是否落在「通往目标的那条顶层分支」上。
bool _onTargetBranch(String rel, String? targetBranch) =>
    targetBranch != null && p.split(rel).first == targetBranch;

/// 由「相对源根的目录 + 文件」组装唯一的一份扫描产物。
///
/// [_scan] 与 [_planFromKnownTree] 都走这里：排序、`totalBytes`、`topLevels`、
/// `entryFileTotals` 只有这一份实现，两条来源不可能算出不同结果（复用预扫
/// 不等于换一套口径）。
_FastCopyPlan _composePlan({
  required List<String> dirs,
  required List<_FastCopyFile> files,
}) {
  dirs.sort((a, b) {
    final depth = p.split(a).length.compareTo(p.split(b).length);
    if (depth != 0) return depth;
    return a.compareTo(b);
  });
  files.sort((a, b) => a.rel.compareTo(b.rel));

  final topLevels = <String>{};
  final entryFileTotals = <String, int>{};
  var totalBytes = 0;
  // 目录先登记（可能 0 文件，例如空目录），再按文件累加：与旧实现在遍历中
  // 边发现边登记完全等价 —— 两者都只产出一组 top -> 文件数。
  for (final rel in dirs) {
    final top = _topOf(rel);
    topLevels.add(top);
    entryFileTotals.putIfAbsent(top, () => 0);
  }
  for (final file in files) {
    totalBytes += file.size;
    final top = _topOf(file.rel);
    topLevels.add(top);
    entryFileTotals[top] = (entryFileTotals[top] ?? 0) + 1;
  }
  return _FastCopyPlan(
    dirs: dirs,
    files: files,
    totalBytes: totalBytes,
    topLevels: topLevels,
    entryFileTotals: entryFileTotals,
  );
}

/// 遍历整棵源树，产出「目录 / 文件 / 字节」的扁平清单。
///
/// ## ⚠️ 名字陷阱：这里的 scan 是**目录树遍历**，不是媒体扫描
///
/// 它和 [FastCopyProbe.scanUs]（只记这趟遍历的耗时）都不是
/// `MediaScannerConnection` / `MediaStore` 那一套东西。本文件与
/// `copy_kernel.dart`、`download_directory_migration.dart` 全链**没有任何**
/// `invokeMethod` / `MethodChannel` / `contentResolver` 调用。
///
/// 媒体扫描是另一条通道：`download_media_visibility.dart` →
/// `shiki.picakeep/migration_media` → `MigrationMediaScanner.kt`，只由
/// `.nomedia` 的写入/撤销驱动，默认配置（`download_root_media_visible=false`）
/// 下 `scanFile` 一次都不调，且调用点全在复制循环之外。
///
/// 写这段是因为**已经有人据此走错方向**：看到复制期的 `scan=` 就断定
/// 「复制路径在扫媒体、所以慢 2 倍」，于是去查扫描器 —— 而媒体扫描与
/// `create` 速率无关。真因见 `docs/架构/transfer.md` 的「性能事实」。
Future<_FastCopyPlan> _scan(
  String sourceRoot,
  String targetRoot, {
  bool Function()? shouldStop,
}) async {
  final source = p.normalize(p.absolute(sourceRoot));
  final target = p.normalize(p.absolute(targetRoot));
  final targetBranch = _targetBranchOf(source, target);
  final dirs = <String>[];
  final files = <_FastCopyFile>[];
  var scanned = 0;
  if (shouldStop?.call() ?? false) {
    return _composePlan(dirs: dirs, files: files);
  }

  await for (final entity in Directory(source).list(
    recursive: true,
    followLinks: false,
  )) {
    if (shouldStop?.call() ?? false) break;
    // 目录流可连续投递微任务；定期让控制端的取消消息进入事件循环。
    if (++scanned % 256 == 0) {
      await Future<void>.delayed(Duration.zero);
      if (shouldStop?.call() ?? false) break;
    }
    final rel = p.relative(entity.path, from: source);
    if (_isRootMetaRel(rel)) continue;
    if (_onTargetBranch(rel, targetBranch)) continue;
    if (entity is Link) {
      throw FileSystemException('目录内含链接，不能迁移', entity.path);
    }
    if (entity is Directory) {
      dirs.add(rel);
    } else if (entity is File) {
      // statSync：FUSE 上每次异步 stat 都要过一次 IO 线程池（129 实测）。
      final size = entity.statSync().size;
      files.add(_FastCopyFile(rel, size));
    } else {
      throw FileSystemException('不支持的条目类型，无法迁移', entity.path);
    }
  }

  return _composePlan(dirs: dirs, files: files);
}

/// 由调用方给的清单组装扫描产物：**零 IO**（不遍历、不 stat）。
///
/// 过滤口径必须与 [_scan] 逐字一致（根级控制文件 / 通往目标的分支），否则
/// 「复用预扫」会悄悄改变复制的文件集合。
///
/// 清单里出现源根之外的路径时**抛错**而不是跳过：静默丢文件时
/// `files == totalFiles` 仍然成立，会被判成功并在清理阶段删源。
_FastCopyPlan _planFromKnownTree(
  String source,
  String target,
  FastCopyKnownTree known,
) {
  final targetBranch = _targetBranchOf(source, target);
  final dirs = <String>[];
  final files = <_FastCopyFile>[];

  String relOf(String absolute, String kind) {
    final normalized = p.normalize(p.absolute(absolute));
    if (normalized == source || !p.isWithin(source, normalized)) {
      throw FileSystemException('预扫清单不在源根内，回退扫描（$kind）', absolute);
    }
    return p.relative(normalized, from: source);
  }

  for (final absolute in known.directories) {
    final rel = relOf(absolute, '目录');
    if (_isRootMetaRel(rel) || _onTargetBranch(rel, targetBranch)) continue;
    dirs.add(rel);
  }
  for (final entry in known.fileSizes.entries) {
    final rel = relOf(entry.key, '文件');
    if (_isRootMetaRel(rel) || _onTargetBranch(rel, targetBranch)) continue;
    files.add(_FastCopyFile(rel, entry.value));
  }

  return _composePlan(dirs: dirs, files: files);
}

/// 扫描 [sourceRoot] 并把全部内容复制到 [targetRoot]。
///
/// 目标根必须是「全新」的（见 [isFastCopyTargetFresh]）；调用方负责判断。
/// 本函数不删源；失败/取消时保留已写文件，由迁移层决定是否 cleanup。
Future<FastCopyResult> runFastCopy({
  required String sourceRoot,
  required String targetRoot,
  void Function(FastCopyProgress progress)? onProgress,
  bool Function()? shouldStop,

  /// 调用方（迁移入口预扫）已经拿到的源树清单。
  ///
  /// 非 null 时**跳过** [_scan]：不遍历目录、不逐文件 `statSync`，只用纯内存
  /// 归类组装同一份 plan；null 时行为与改动前逐字一致（自己扫）。
  /// 预扫被预算打断或任一条目读失败时，调用方必须传 null（见
  /// `download_directory_migration.dart` 的 `_scanAndOrderBySizeDescending`）。
  FastCopyKnownTree? knownTree,

  /// `<= 0` = 用 [effectiveFastCopyWorkers]（构建期 define / 默认 4）。
  int workerCount = 0,

  /// `<= 0` = 用 [effectiveFastCopyWriteChunkBytes]（构建期 define / 默认
  /// 128 KiB）。台架要在一台设备上跑 128K/512K 两档时显式传入。
  int writeChunkBytes = 0,

  /// false 对照 TwinTrack 直接写 read 返回块的路径；默认保留 readInto。
  /// 真机对照未测出 read 的吞吐收益，不能把少一次内存复制当成性能结论。
  bool readIntoBuffer = true,

  /// Prefer different active parent directories while keeping all workers busy.
  /// One worker retains the original file order.
  bool spreadDirectories = true,

  /// 后台模式至少 50ms；显式本地诊断中 `<= 0` 保留每文件完成/每 4MiB。
  int progressIntervalMs = kFastCopyProgressIntervalMs,

  /// 默认后台执行。闭包 seam、IOOverrides 或在飞计数诊断
  /// 自动保留在当前 isolate；可显式指定模式，后台模式拒绝不可传输的 seam。
  FastCopyExecutionMode? executionMode,
}) async {
  debugFastCopyInvocationCount++;
  final hasLocalSeams = debugFastCopyFileFails != null ||
      debugFastCopyReadProbe != null ||
      debugTrackFileCopyInFlight;
  final mode = executionMode ??
      debugFastCopyExecutionModeOverride ??
      (hasLocalSeams || IOOverrides.current != null
          ? FastCopyExecutionMode.currentIsolate
          : FastCopyExecutionMode.backgroundIsolate);
  if (mode == FastCopyExecutionMode.backgroundIsolate && hasLocalSeams) {
    throw StateError('后台复制不能使用当前 isolate 的闭包/在飞计数 seam；'
        '请显式选择 currentIsolate，或使用不注入 seam 的后台测试');
  }
  debugFastCopyLastExecutionMode = mode;
  final workers = workerCount > 0
      ? workerCount.clamp(1, kFastCopyWorkerCountMax).toInt()
      : effectiveFastCopyWorkers();
  final chunk = writeChunkBytes > 0
      ? writeChunkBytes.clamp(4 * 1024, 512 * 1024).toInt()
      : effectiveFastCopyWriteChunkBytes();
  if (mode == FastCopyExecutionMode.backgroundIsolate) {
    return _runFastCopyInBackground(
      sourceRoot: sourceRoot,
      targetRoot: targetRoot,
      onProgress: onProgress,
      shouldStop: shouldStop,
      knownTree: knownTree,
      workerCount: workers,
      writeChunkBytes: chunk,
      readIntoBuffer: readIntoBuffer,
      spreadDirectories: spreadDirectories,
      progressIntervalMs: progressIntervalMs,
    );
  }
  return _runFastCopyLocal(
    sourceRoot: sourceRoot,
    targetRoot: targetRoot,
    onProgress: onProgress,
    shouldStop: shouldStop,
    knownTree: knownTree,
    workerCount: workers,
    writeChunkBytes: chunk,
    readIntoBuffer: readIntoBuffer,
    spreadDirectories: spreadDirectories,
    progressIntervalMs: progressIntervalMs,
    executionMode: mode,
  );
}

Future<FastCopyResult> _runFastCopyLocal({
  required String sourceRoot,
  required String targetRoot,
  required int workerCount,
  required int writeChunkBytes,
  required bool readIntoBuffer,
  required bool spreadDirectories,
  required int progressIntervalMs,
  required FastCopyExecutionMode executionMode,
  FastCopyKnownTree? knownTree,
  void Function(FastCopyProgress progress)? onProgress,
  bool Function()? shouldStop,
}) async {
  const probe = kFastProbeEnabled;
  if (probe) fastCopyProbe.reset();
  final wallWatch = probe ? (Stopwatch()..start()) : null;

  final source = p.normalize(p.absolute(sourceRoot));
  final target = p.normalize(p.absolute(targetRoot));
  final scanWatch = probe ? (Stopwatch()..start()) : null;
  final plan = knownTree == null
      ? await _scan(source, target, shouldStop: shouldStop)
      : _planFromKnownTree(source, target, knownTree);
  if (probe) {
    fastCopyProbe
      ..scanUs += scanWatch!.elapsedMicroseconds
      ..planReused = knownTree != null;
  }

  final failures = <String>[];
  final failedEntries = <String>{};
  final completedEntries = <String>{};
  final doneByEntry = <String, int>{};
  final created = <String>{p.normalize(target)};
  final pendingDirsByEntry = <String, int>{};
  for (final rel in plan.dirs) {
    final top = _topOf(rel);
    pendingDirsByEntry[top] = (pendingDirsByEntry[top] ?? 0) + 1;
  }

  final mkdirWatch = probe ? (Stopwatch()..start()) : null;
  // knownTree 组装是同步内存工作；建目录前必须先接收已到达的取消信号。
  await Future<void>.delayed(Duration.zero);
  var cancelled = shouldStop?.call() ?? false;
  if (!cancelled) await Directory(target).create(recursive: true);
  for (final rel in plan.dirs) {
    if (cancelled || (shouldStop?.call() ?? false)) {
      cancelled = true;
      break;
    }
    final full = p.join(target, rel);
    final key = p.normalize(full);
    try {
      if (created.add(key)) await Directory(full).create(recursive: true);
      final top = _topOf(rel);
      pendingDirsByEntry[top] = pendingDirsByEntry[top]! - 1;
    } catch (e) {
      failures.add('$rel: ${_describeError(e)}');
      failedEntries.add(_topOf(rel));
    }
  }
  if (probe) fastCopyProbe.mkdirUs += mkdirWatch!.elapsedMicroseconds;

  var doneFiles = 0;
  var doneBytes = 0;
  final directoriesSpread = spreadDirectories && workerCount > 1;
  final queue =
      _FastCopyQueue(plan.files, spreadDirectories: directoriesSpread);
  var lastCompletedRel = '';
  var lastCompletedBytes = 0;
  var lastCompletedSize = 0;

  final resolvedChunk = writeChunkBytes > 0
      ? writeChunkBytes.clamp(4 * 1024, 512 * 1024).toInt()
      : effectiveFastCopyWriteChunkBytes();

  // 只有需要回调时才建时钟：`onProgress == null` 的裸复制 benchmark 保持
  // 零额外时钟读取。
  final progressClock = onProgress == null || progressIntervalMs <= 0
      ? null
      : (Stopwatch()..start());
  final progressIntervalUs = progressIntervalMs * 1000;
  var lastProgressUs = -1;

  /// 时间片是否到点。只在 `progressIntervalMs > 0` 时调用。
  ///
  /// 单 isolate 下 `lastProgressUs` 的读改写发生在同步段；4 个 worker 不会
  /// 同时进入，因此不需要锁。
  bool takeProgressSlot() {
    if (progressClock == null) return false;
    final nowUs = progressClock.elapsedMicroseconds;
    if (lastProgressUs >= 0 && nowUs - lastProgressUs < progressIntervalUs) {
      return false;
    }
    lastProgressUs = nowUs;
    return true;
  }

  void report(String rel, int currentBytes, int currentTotal,
      {bool complete = false}) {
    final callback = onProgress;
    if (callback == null) return;
    final progress = FastCopyProgress(
      doneFiles: doneFiles,
      totalFiles: plan.files.length,
      doneBytes: doneBytes,
      totalBytes: plan.totalBytes,
      currentRel: rel,
      currentFileBytes: currentBytes,
      currentFileTotalBytes: currentTotal,
      isFileComplete: complete,
    );
    if (kFastProbeEnabled) {
      // 只包住回调本身（含 MigrationTask.report 的对象构造/速度/ETA/合并
      // 定时器）；FastCopyProgress 的构造在外面，单独算进上层成本也不大。
      final watch = Stopwatch()..start();
      callback(progress);
      fastCopyProbe.reportUs += watch.elapsedMicroseconds;
      fastCopyProbe.reportCalls++;
    } else {
      callback(progress);
    }
  }

  Future<void> worker() async {
    final buffer = readIntoBuffer || debugFastCopyReadProbe != null
        ? Uint8List(kCopyKernelReadBlockBytes)
        : null;
    while (true) {
      if (cancelled || (shouldStop?.call() ?? false)) {
        cancelled = true;
        return;
      }
      // 必须在 await 之前同步取走；Dart 单 isolate 下这就是无锁队列。
      final file = queue.take();
      if (file == null) return;
      final sourceFile = File(p.join(source, file.rel));
      final targetFile = p.join(target, file.rel);
      var currentBytes = 0;
      var lastReported = 0;
      final CopyKernelMetrics? metrics =
          kFastProbeEnabled ? CopyKernelMetrics() : null;
      final CopyKernelOutcome outcome;
      // 在飞计数包住真正的单文件复制（含失败注入），与条目级路径同口径。
      debugFileCopyEnter();
      try {
        if (debugFastCopyFileFails?.call(file.rel) ?? false) {
          throw FileSystemException('测试注入：复制失败', sourceFile.path);
        }
        outcome = await copyFileTo(
          sourceFile,
          targetFile,
          knownSize: file.size,
          // **读到 `knownSize` 就停**，不再"多读一次到 EOF"。
          //
          // `readToEof: true` 每文件固定多 1 次 read（含 0 字节与整块文件），
          // 真机 5,773 文件 = 2.71 s 墙钟（3.4%），是本链最大的一笔可省的读。
          // 安全阀换成 `detectSourceGrowth`：读完上界后对**源句柄** fstat 一次，
          // 源在预扫之后变大 ⇒ 判失败并保留源（不静默截断），代价比一次 read 低。
          readToEof: false,
          detectSourceGrowth: true,
          preallocate: false,
          readBuffer: buffer,
          writeChunkBytes: resolvedChunk,
          metrics: metrics,
          // 单测/台架 seam：默认 null ⇒ 内核直接 `readInto`，生产行为不变。
          readProbe: debugFastCopyReadProbe,
          onBytes: (delta) {
            currentBytes += delta;
            if (onProgress == null) return;
            final bool shouldReport;
            if (progressIntervalMs > 0) {
              // 时间片模式：每 50 ms 最多一帧，不再每文件一帧。
              shouldReport = takeProgressSlot();
            } else {
              // 旧行为：每 4 MiB 一帧；文件完成帧在下面。
              shouldReport =
                  currentBytes - lastReported >= kFastCopyProgressStepBytes;
            }
            if (shouldReport) {
              lastReported = currentBytes;
              report(file.rel, currentBytes, file.size);
            }
          },
        );
        final reason = outcome.failureReason;
        if (reason != null) {
          throw FileSystemException(reason, targetFile);
        }
      } catch (e) {
        failures.add('${file.rel}: ${_describeError(e)}');
        failedEntries.add(_topOf(file.rel));
        continue;
      } finally {
        queue.release(file);
        debugFileCopyLeave();
        // 失败也要把已发生的 syscall 耗时计入归因（异常路径往往最贵）。
        if (metrics != null) fastCopyProbe.addKernel(metrics);
      }
      doneFiles++;
      doneBytes += outcome.writtenBytes;
      final top = _topOf(file.rel);
      doneByEntry[top] = (doneByEntry[top] ?? 0) + 1;
      lastCompletedRel = file.rel;
      lastCompletedBytes = outcome.writtenBytes;
      lastCompletedSize = file.size;
      final bool completeReport =
          progressIntervalMs > 0 ? takeProgressSlot() : true;
      if (completeReport) {
        report(file.rel, outcome.writtenBytes, file.size, complete: true);
      }
    }
  }

  final workers = workerCount > 0
      ? workerCount.clamp(1, kFastCopyWorkerCountMax).toInt()
      : effectiveFastCopyWorkers();
  final workerWatch = probe ? (Stopwatch()..start()) : null;
  await Future.wait(<Future<void>>[
    for (var i = 0; i < workers; i++) worker(),
  ]);
  if (probe) {
    fastCopyProbe.workerUs += workerWatch!.elapsedMicroseconds;
  }

  // 最后一个文件的在飞 IO 也必须等它收口，再确定取消终态；不 kill isolate。
  cancelled = cancelled || (shouldStop?.call() ?? false);
  // 终帧不受时间片限制，包括空目录、全失败与取消，最终值不可丢。
  if (onProgress != null) {
    report(
      lastCompletedRel,
      lastCompletedBytes,
      lastCompletedSize,
      complete: true,
    );
  }

  for (final top in plan.topLevels) {
    if (!failedEntries.contains(top) &&
        (pendingDirsByEntry[top] ?? 0) == 0 &&
        (doneByEntry[top] ?? 0) == (plan.entryFileTotals[top] ?? 0)) {
      completedEntries.add(top);
    }
  }

  if (probe) {
    fastCopyProbe
      ..files = doneFiles
      ..bytes = doneBytes
      ..wallUs += wallWatch!.elapsedMicroseconds;
  }

  return FastCopyResult(
    files: doneFiles,
    bytes: doneBytes,
    failures: List<String>.unmodifiable(failures),
    cancelled: cancelled,
    totalFiles: plan.files.length,
    totalBytes: plan.totalBytes,
    completedEntries: Set<String>.unmodifiable(completedEntries),
    failedEntries: Set<String>.unmodifiable(failedEntries),
    planReused: knownTree != null,
    directoriesSpread: directoriesSpread,
    executionMode: executionMode,
  );
}

String _describeError(Object error) {
  if (error is FileSystemException) {
    // 失败项已经带相对路径前缀（`rel: message`），这里不再拼绝对路径：
    // 日志会随用户反馈导出，不能泄露完整共享存储路径（080 R6 同口径）。
    final message = error.message.trim();
    return message.isEmpty ? error.toString() : message;
  }
  return error.toString();
}
