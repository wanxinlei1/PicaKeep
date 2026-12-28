/// TwinTrack 单文件复制内核（纯 `dart:io`，不依赖 Flutter）。
///
/// 设计目标只有一个：把“一个文件从源路径搬到目标路径”做成可独立验证、
/// 不掺业务状态的内核。上层 `copyFileWithProgress` 只负责解析构建开关、
/// 汇总进度与维护测试计数。
///
/// 关键行为与 TwinTrack `copy_worker.dart` 的 `_write` / `_verifyLength` 对齐：
/// - 512 KiB 块读，默认按 128 KiB 切片写（FUSE 的 `max_write` 通常是 128 KiB）；
/// - 可选预分配：`truncate(size)` 后**必须** `setPosition(0)`，否则会从末尾
///   再写一遍，目标长度翻倍而逻辑写入量仍是 size（TwinTrack 踩过的坑）；
/// - 写句柄的 `length()`（fstat）在 `close()` 前取，失败只告警并由调用方回退
///   路径 stat；
/// - 成功判据是双判：`writtenBytes >= knownSize` 且 `actualLength == knownSize`。
///   只判磁盘长度会被预分配骗过（truncate 后长度本来就是源大小，即使 0 字节
///   也没写）；只判逻辑写入量则抓不到指针错位导致的 2×size；
/// - 上界模式（读到 `knownSize` 就停）还要过一次 `detectSourceGrowth`：
///   源句柄 fstat 比写入量大 ⇒ 源在扫描后变大，判失败并保留源，**不静默截断**；
/// - 默认不写 mtime、不 fsync，与 TwinTrack 一致。需要 fsync 的旧构建开关由
///   适配层显式传入。
///
/// 本内核**不处理取消**：现有 `copyFileWithProgress` 没有取消参数，迁移引擎
/// 也在文件粒度上做中断。若未来要在块间取消，应在这里加显式 token，而不是
/// 用回调抛异常模拟。
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// 顺序读块：对齐 TwinTrack `TransferConfig.blockReadBytes`。
const int kCopyKernelReadBlockBytes = 512 * 1024;

/// 写切片：对齐 TwinTrack `TransferConfig.writeChunkBytes`。
///
/// 读可以 512 KiB，但一次 `writeFrom(512 KiB)` 会被 FUSE 拆成多个 128 KiB
/// 请求；主动切片让每次写正好落在一次请求内。`writeChunkBytes <= 0` 表示
/// 不分片（保留 PicaKeep 130 轮实测的整块写档位）。
const int kCopyKernelWriteChunkBytes = 128 * 1024;

/// 预分配下限：小于它的文件跳过 `truncate`。
///
/// 小文件单次 `truncate` 的固定成本可能超过写入本身；该阈值与
/// TwinTrack `TransferConfig.preallocateMinBytes` 一致。
const int kCopyKernelPreallocateMinBytes = 1024 * 1024;

/// 测试注入：替代 `RandomAccessFile.readInto`，可模拟短读。
typedef CopyKernelReadProbe = Future<int> Function(
  RandomAccessFile input,
  Uint8List buffer,
  int maxBytes,
);

/// 测试注入：替代写句柄的 `length()`，可构造 fstat 失败。
typedef CopyKernelFstatProbe = Future<int> Function(RandomAccessFile output);

/// 可选分项计时。适配层传入后由内核原地累加，即使复制抛异常也能保留已发生
/// 的 syscall 耗时；不传时所有计时代码走 null 分支，不创建 Stopwatch。
///
/// 计数口径（P13）：
/// - `openIn` 是源句柄、`open` 是目标写句柄；
/// - `read` / `write` 是**真正执行的 syscall 次数**（512 KiB 读 + 128 KiB
///   切片写时，一次读会对应多次写）；
/// - `fstat` 是**目标写句柄**的 `length()`（长度双判的第二重）；
/// - `sourceFstat` 是**源句柄**的 `length()`（`detectSourceGrowth` 的复核，
///   见 [copyFileTo]）。它与 `fstat` 分开计：日志里的 `fstat=` 一直是"写句柄
///   fstat"，混在一起会让历史数据失去可比性；
/// - `close` 是输入/输出两个句柄的关闭次数之和；
/// - `onBytes` 是内核每写出一片就调一次的上报回调，不是上层最终 report 次数。
///   它被单独计时，因此 [writeUs] **不含**回调耗时，二者可相加。
///
/// 多 worker 共享的是**不同实例**（每文件一个），由调用方在文件结束后汇总。
class CopyKernelMetrics {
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
  int sourceFstatUs = 0;
  int sourceFstatCalls = 0;
  int closeUs = 0;
  int closeCalls = 0;
  int onBytesUs = 0;
  int onBytesCalls = 0;
}

/// 内核事件钩子。生产适配层用它维护既有测试计数与日志；内核本身不依赖
/// `package:flutter/foundation.dart`，所以不能直接读那些 seam。
class CopyKernelHooks {
  const CopyKernelHooks({
    this.onPreallocate,
    this.onFlush,
    this.onPathStat,
    this.onFstatError,
  });

  /// 真正执行预分配前调用。
  final void Function()? onPreallocate;

  /// 真正执行 `flush()` 前调用。
  final void Function()? onFlush;

  /// 回退路径 stat 前调用。
  final void Function()? onPathStat;

  /// 写句柄 fstat 抛错时调用；内核随后仍会回退路径 stat。
  final void Function(Object error, StackTrace stackTrace)? onFstatError;
}

/// 单文件复制结果。
///
/// I/O 异常（open/read/write/close）会直接抛给调用方；本对象只描述复制流程
/// 走完后的事实，尤其用于长度双判。验证失败不抛异常，让调用方可以统一决定
/// 错误文案（适配层要把它转成既有的 `FileSystemException`）。
class CopyKernelOutcome {
  const CopyKernelOutcome({
    required this.knownSize,
    required this.writtenBytes,
    required this.actualLength,
    required this.fstatUsed,
    required this.usedPathStat,
    required this.preallocated,
    this.readToEof = false,
    this.sourceLength,
    this.sourceLengthError,
    this.fstatError,
    this.pathStatError,
  });

  /// 调用方预扫描得到、作为本次复制上界（或进度基准）的源大小。
  final int knownSize;

  /// 逻辑写入字节数（`writeFrom` 成功返回的切片之和）。
  final int writtenBytes;

  /// `close()` 前 fstat 或回退路径 stat 得到的真实长度；两者都失败时为 null。
  final int? actualLength;

  /// 是否尝试过写句柄 fstat。
  final bool fstatUsed;

  /// 是否使用了路径 stat（fstat 关闭或失败时）。
  final bool usedPathStat;

  /// 是否执行过 truncate + setPosition(0)。
  final bool preallocated;

  /// 是否以「读到真实 EOF」为读取上界（见 [copyFileTo] 的 `readToEof`）。
  final bool readToEof;

  /// 读完 [knownSize] 字节后对**源句柄**做的那次 fstat 的结果；没做（
  /// `detectSourceGrowth == false`）或 fstat 抛错时为 null。
  final int? sourceLength;

  /// 源句柄 fstat 的异常：想复核"源有没有变大"却量不出来。
  final Object? sourceLengthError;

  /// 写句柄 fstat 的异常（已回退路径 stat）；无异常为 null。
  final Object? fstatError;

  /// 回退路径 stat 的异常；成功为 null。
  final Object? pathStatError;

  /// 第一重判据：逻辑写入量不得少于源大小（防短读/提前 EOF）。
  bool get writtenEnough => writtenBytes >= knownSize;

  /// 第二重判据：磁盘实际长度必须等于**本次写入量**（防 truncate 指针错位/写飞）。
  ///
  /// 非 [readToEof] 模式下写入上界就是 [knownSize]，因此等价于
  /// `actualLength == knownSize`；`readToEof` 模式允许源在扫描后增长，
  /// 只要求「写到磁盘的 = 实际写出的」，不能拿旧的 knownSize 判死。
  bool get lengthMatches =>
      readToEof ? actualLength == writtenBytes : actualLength == knownSize;

  /// 源在扫描之后**变大**了：我们按 `knownSize` 停读，多出来的字节没进目标。
  ///
  /// 这就是 `readToEof` 原本防的那件事。判定用源句柄 fstat，不比"多读一次到
  /// EOF"弱：长度是权威值，不受短读/缓冲区大小影响。
  bool get sourceGrewBeyondKnown =>
      sourceLength != null && sourceLength! > writtenBytes;

  /// 双判都通过、且源长度复核没有反证时才成功。
  bool get isSuccess =>
      writtenEnough &&
      lengthMatches &&
      !sourceGrewBeyondKnown &&
      sourceLengthError == null;

  /// 失败原因；成功时为 null。文案由适配层补目标路径。
  String? get failureReason {
    if (sourceLengthError != null) {
      return '复制失败：无法确认源文件是否在统计大小之后变大'
          '（源句柄 fstat 失败：$sourceLengthError）';
    }
    if (sourceGrewBeyondKnown) {
      return '复制失败：源文件在统计大小之后变大了'
          '（扫描时 $knownSize 字节，实际 $sourceLength 字节）；'
          '已按扫描时的大小停止读取，源保留';
    }
    if (!writtenEnough) {
      return '复制失败：写入 $writtenBytes 字节，少于源大小 $knownSize';
    }
    if (!lengthMatches) {
      return '复制后长度不一致：实际 ${actualLength ?? '未知'} 字节，'
          '写出 $writtenBytes 字节（源大小 $knownSize 字节）';
    }
    return null;
  }
}

/// 把 [source] 复制到 [targetPath]。
///
/// 调用方负责保证目标父目录存在；本函数会以 [FileMode.write] 打开目标，
/// 因此会先截断旧内容。失败时不会删除半成品，由上层按事务语义清理。
///
/// [knownSize] 是扫描阶段拿到的源大小，默认同时是**读取上界**和验证基准：
/// 如果源在扫描后被追加内容，本内核只复制扫描时的大小（TwinTrack 的同款语义）。
///
/// [readToEof] 为 true 时只把 [knownSize] 当**进度/完整性基准**，读取上界是
/// 真实 EOF。迁移适配层必须打开它：`copyFileWithProgress(knownTotal:)` 的既有
/// 契约是「knownTotal 只影响进度分母，绝不截断输出」。
///
/// [detectSourceGrowth] 是**读了 `knownSize` 就停**时的安全阀：
/// 读完上界后对**源句柄**做一次 `fstat`，长度大于写入量 ⇒ 判失败（不静默截断）。
/// 它替代的是 `readToEof` 那次"多读一次到 EOF"的探测读：5,773 文件上那一次读
/// 值 2.71 s 墙钟（3.4%），而一次 `fstat` 同机实测只值它的 1/3–1/6。
/// 只有 `readToEof == false` 时才有意义 —— `readToEof` 本来就会读到真实 EOF，
/// 源变大是**照实复制**，不判失败。
///
/// 两种模式下的判据：
/// - 默认（`readToEof == false`）：`written >= knownSize` 且
///   `actualLength == knownSize` —— 多写和少写都判失败；开了
///   [detectSourceGrowth] 还要求源句柄 fstat 的长度不大于写入量；
/// - `readToEof == true`：`written >= knownSize`（源不能比扫描时更小）且
///   `actualLength == written`（写到磁盘的必须等于实际写出的）—— 源在扫描后
///   变长时照实复制，不会截断，也不会把「多出来的字节」误判成写飞。
///
/// 源在扫描后**变小**时 `written < knownSize` 仍判失败：迁移随后会用
/// `scan.sizes` 做条目级交叉校验并保留源，下一轮按新大小重扫。这是刻意的
/// 保守选择 —— 宁可多跑一轮，也不让一份与扫描快照不符的副本进入删源流程。
Future<CopyKernelOutcome> copyFileTo(
  File source,
  String targetPath, {
  required int knownSize,
  void Function(int delta)? onBytes,
  bool preallocate = false,
  int writeChunkBytes = kCopyKernelWriteChunkBytes,
  int readBlockBytes = kCopyKernelReadBlockBytes,
  Uint8List? readBuffer,
  bool fsync = false,
  bool fstat = true,
  bool readToEof = false,
  bool detectSourceGrowth = false,
  CopyKernelReadProbe? readProbe,
  CopyKernelFstatProbe? fstatProbe,
  CopyKernelHooks? hooks,
  CopyKernelMetrics? metrics,
}) async {
  if (knownSize < 0) {
    throw ArgumentError.value(knownSize, 'knownSize', '不能为负数');
  }
  if (readBlockBytes <= 0) {
    throw ArgumentError.value(readBlockBytes, 'readBlockBytes', '必须大于 0');
  }
  if (writeChunkBytes < 0) {
    throw ArgumentError.value(
      writeChunkBytes,
      'writeChunkBytes',
      '不能为负数；0 表示不分片',
    );
  }
  // Async readInto also allocates the native reply, then copies it into the
  // supplied buffer (Dart _RandomAccessFile.readInto). With no explicit buffer,
  // write the chunk returned by read directly, as TwinTrack does.
  final buffer =
      readBuffer ?? (readProbe != null ? Uint8List(readBlockBytes) : null);
  final requiredBufferBytes =
      readToEof ? readBlockBytes : math.min(readBlockBytes, knownSize);
  if (buffer != null && buffer.length < requiredBufferBytes) {
    throw ArgumentError.value(
      buffer.length,
      'readBuffer',
      '长度不足，至少需要 $requiredBufferBytes 字节',
    );
  }

  final metricSw = metrics == null ? null : (Stopwatch()..start());
  final input = await source.open();
  if (metrics != null) {
    metrics.openInUs += metricSw!.elapsedMicroseconds;
    metrics.openInCalls++;
    metricSw.reset();
  }
  RandomAccessFile? output;
  var written = 0;
  var preallocated = false;
  int? handleLength;
  int? sourceLength;
  Object? sourceLengthError;
  Object? fstatError;
  Object? closeError;
  StackTrace? closeStackTrace;

  try {
    // ⚠️ 这一行（建目标文件 = `open(O_CREAT|O_TRUNC)`）是整条复制链最贵的单次
    // 系统调用（FUSE 上约 **13.5 ms/文件**，sdcardfs 只要 0.18 ms），但**并发
    // 不会给它加价** —— 同一目录里多线程只是排队。
    //
    // 同机两套台架（主力机 22127RK46C / Android 14，`/storage/emulated` 是
    // `/dev/fuse`）：
    // - `tool/probe_main.dart`（同一份 `runFastCopy`）：`openOut` 单次
    //   **2.02 ms（1 worker）→ 25.9–40.3 ms（4 worker）**；
    // - `createbench`（N=1,000、每次全新目录、pthread 齐步）：同一目录
    //   1 / 2 / 4 / 8 线程的**总耗时恒定 13.1–13.8 s**，只有单次 `open` 的
    //   延迟被排队拉长（p50 11 → 26 → 52 → 108 ms）；**跨目录**才真并行
    //   （8 线程 3.94 s ≈ 254 文件/s）。
    // ⇒ 上面那个 25.9–40.3 ms 是**排队等待**，不是单次成本。Dart 侧
    // `p_io = 3.99` 说明 4 个 worker 确实各在飞一个 IO，是**挤在同一目录**
    // 才换不到吞吐。
    //
    // 结论：慢的原因不是这段代码写错了，是 FUSE 上新建 inode 太贵。
    // **提速别靠"多开 worker"**，要并行必须让 worker 落在不同目录（先按目录
    // 分组再分发）。改这里之前先读 `docs/架构/transfer.md` 的「性能事实」，
    // 数据出处 `docs/迁移交接/40-测量-真机基线-修复前.md` §0.2 / §0.4。
    // 也别再往"是不是媒体扫描抢了 IO"那条路上查，已经排除。
    final out = await File(targetPath).open(mode: FileMode.write);
    output = out;
    if (metrics != null) {
      metrics.openUs += metricSw!.elapsedMicroseconds;
      metrics.openCalls++;
      metricSw.reset();
    }

    if (preallocate && knownSize >= kCopyKernelPreallocateMinBytes) {
      hooks?.onPreallocate?.call();
      await out.truncate(knownSize);
      // truncate 会把文件指针推到末尾；不归零就会从 size 处继续写。
      await out.setPosition(0);
      preallocated = true;
    }

    var remaining = readToEof ? null : knownSize;
    while (remaining == null || remaining > 0) {
      final maxRead = remaining == null
          ? readBlockBytes
          : math.min(readBlockBytes, remaining);
      if (metrics != null) metricSw!.reset();
      final Uint8List chunk;
      final int read;
      if (buffer == null) {
        chunk = await input.read(maxRead);
        read = chunk.length;
      } else {
        read = readProbe != null
            ? await readProbe(input, buffer, maxRead)
            : await input.readInto(buffer, 0, maxRead);
        chunk = buffer;
      }
      if (metrics != null) {
        metrics.readUs += metricSw!.elapsedMicroseconds;
        metrics.readCalls++;
        metricSw.reset();
      }
      if (read < 0 || read > maxRead) {
        throw StateError('读句柄返回非法字节数 $read（上界 $maxRead）');
      }
      // 0 才是 EOF。短读（0 < read < maxRead）必须继续循环，不能当成结束。
      if (read == 0) {
        break;
      }

      var offset = 0;
      while (offset < read) {
        final n = writeChunkBytes <= 0
            ? read - offset
            : math.min(writeChunkBytes, read - offset);
        if (metrics != null) metricSw!.reset();
        await out.writeFrom(chunk, offset, offset + n);
        if (metrics != null) {
          // 只计 writeFrom 本身：onBytes 的耗时单独进 onBytesUs，避免把
          // 上层进度回调算成“写系统调用”。
          metrics.writeUs += metricSw!.elapsedMicroseconds;
          metrics.writeCalls++;
          metricSw.reset();
        }
        written += n;
        offset += n;
        if (onBytes != null) {
          if (metrics != null) metricSw!.reset();
          onBytes(n);
          if (metrics != null) {
            metrics.onBytesUs += metricSw!.elapsedMicroseconds;
            metrics.onBytesCalls++;
          }
        }
      }
      if (remaining != null) {
        remaining -= read;
        if (remaining < 0) remaining = 0;
      }
    }

    // 读到 `knownSize` 就停的模式下，源在**扫描之后变大**多出来的字节不会进
    // 目标。旧写法用「再多读一次到 EOF」发现它（每文件 +1 次 read）；
    // 这里换成对源句柄 fstat 一次 —— 长度是权威值，且比一次 read 便宜。
    //
    // 只在上界模式做：`readToEof` 本来就读到真实 EOF，不需要复核。
    if (detectSourceGrowth && !readToEof) {
      if (metrics != null) {
        metricSw!.reset();
        metrics.sourceFstatCalls++;
      }
      try {
        sourceLength = await input.length();
      } catch (error) {
        // 拿不到证据 ⇒ 不许判成功（本文件既有口径：量不出就拒绝，不猜）。
        sourceLengthError = error;
      } finally {
        if (metrics != null) {
          metrics.sourceFstatUs += metricSw!.elapsedMicroseconds;
        }
      }
    }

    if (fsync) {
      hooks?.onFlush?.call();
      await out.flush();
    }

    if (fstat) {
      // 必须在 close 前取：close 之后句柄失效。失败不判死，留给路径 stat。
      if (metrics != null) {
        metricSw!.reset();
        metrics.fstatCalls++;
      }
      try {
        handleLength =
            fstatProbe != null ? await fstatProbe(out) : await out.length();
      } catch (error, stackTrace) {
        fstatError = error;
        hooks?.onFstatError?.call(error, stackTrace);
      } finally {
        if (metrics != null) metrics.fstatUs += metricSw!.elapsedMicroseconds;
      }
    }
  } finally {
    // 两个句柄必须各关一次；任何一个关失败都不能阻止另一个释放。
    if (metrics != null) {
      metricSw!.reset();
      // output 为 null 说明目标打开失败，只关输入句柄；不能虚报一次 close。
      metrics.closeCalls += output == null ? 1 : 2;
    }
    try {
      await output?.close();
    } catch (error, stackTrace) {
      closeError ??= error;
      closeStackTrace ??= stackTrace;
    }
    try {
      await input.close();
    } catch (error, stackTrace) {
      closeError ??= error;
      closeStackTrace ??= stackTrace;
    }
    if (metrics != null) metrics.closeUs += metricSw!.elapsedMicroseconds;
  }

  // 只有 body 正常走完才会到这里；若 body 已抛异常，上面的 finally 不会
  // 用 close 异常覆盖它（Dart 会继续传播原异常）。
  if (closeError != null) {
    Error.throwWithStackTrace(closeError, closeStackTrace!);
  }

  var actualLength = handleLength;
  var usedPathStat = false;
  Object? pathStatError;
  if (actualLength == null) {
    usedPathStat = true;
    hooks?.onPathStat?.call();
    try {
      actualLength = await File(targetPath).length();
    } catch (error) {
      pathStatError = error;
    }
  }

  return CopyKernelOutcome(
    knownSize: knownSize,
    writtenBytes: written,
    actualLength: actualLength,
    fstatUsed: fstat,
    usedPathStat: usedPathStat,
    preallocated: preallocated,
    readToEof: readToEof,
    sourceLength: sourceLength,
    sourceLengthError: sourceLengthError,
    fstatError: fstatError,
    pathStatError: pathStatError,
  );
}
