/// Full-resolution JM restoration with serialized decode and bounded encoding.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep_image_engine/picakeep_image_engine.dart';

import '../image_pipeline/image_work_scheduler.dart';
import '../image_pipeline/jm_recombine_schedule_policy.dart';
import '../jm_download_image_encoding.dart';
import '../jm_recombine_memory.dart';
import '../jm_recombine_schedule.dart';
import '../log.dart';
import 'jm_streaming_encoder.dart';
import 'reader_image_limits.dart';
import 'stream_image_provider.dart';

const String kJmScrambleId = '220980';

/// A source-restoration refusal. Display resizing cannot repair this condition.
class JmRecombineLimit extends ReaderImageLimit {
  const JmRecombineLimit(
    super.reason, {
    required this.encodedBytes,
    this.width,
    this.height,
    this.estimatedWorkingBytes,
    this.limitStage,
    this.encoding,
    this.ceilingBytes,
  });

  final int encodedBytes;
  final int? width, height;

  /// Null when the untrusted arithmetic exceeds the exact JSON integer range.
  final int? estimatedWorkingBytes;

  /// `decode` or `encode` when the refusing phase is known. `input` means the
  /// 64 MiB compressed-input cap (raising the memory ceiling cannot help).
  final String? limitStage;
  final JmDownloadImageEncoding? encoding;

  /// The ceiling in force for this refusal. Null means the historical 128 MiB
  /// default, which keeps legacy exact JSON maps unchanged.
  final int? ceilingBytes;
  int get maximumWorkingBytes =>
      ceilingBytes ?? JmRecombineLimits.maximumWorkingBytes;

  @override
  String get message => switch (reason) {
        'jm-recombine-animation' => '暂不支持对 JM 动态图片重组，无法保持完整动画；原文件未修改。',
        'jm-recombine-jpeg-dimensions' =>
          '此图片尺寸超出 JPEG 格式限制，请改用 PNG 无损保存；原文件未修改。',
        'jm-recombine-output-budget' => 'JM 重组图片的编码结果超出安全内存预算；原文件未修改。',
        // 64 MiB 压缩输入是独立硬上限：调高"重组内存上限"没有用，不能指路。
        'jm-recombine-budget' when limitStage == 'input' =>
          '压缩输入超过 64 MiB 上限，无法重组此图片；原文件未修改。',
        'jm-recombine-budget'
            when maximumWorkingBytes >= maximumJmRecombineMemoryBytes =>
          'JM 图片重组超出安全内存预算：已到上限 ${maximumWorkingBytes >> 20} MiB，此页仍超出，暂时无法处理此图片；原文件未修改。',
        'jm-recombine-budget' =>
          'JM 图片重组超出安全内存预算：当前上限 ${maximumWorkingBytes >> 20} MiB；可在 设置 → 下载 → 禁漫 (jm) 网络 → JM 图片重组内存上限 里调高；原文件未修改。',
        _ => 'JM 图片重组超出安全内存预算，暂时无法处理此图片；原文件未修改。',
      };

  @override
  String toString() => '$message ${jsonEncode({
            'reason': reason,
            'encodedBytes': encodedBytes,
            if (width != null) 'width': width,
            if (height != null) 'height': height,
            if (estimatedWorkingBytes != null)
              'estimatedWorkingBytes': estimatedWorkingBytes,
            'maximumWorkingBytes': maximumWorkingBytes,
            if (limitStage != null) 'limitStage': limitStage,
            if (encoding != null) 'encoding': encoding!.value,
            if (ceilingBytes != null &&
                ceilingBytes != JmRecombineLimits.maximumWorkingBytes)
              'ceilingBytes': ceilingBytes,
          })}';
}

/// Working-buffer model paired with the encoder's real allocations.
///
/// `working = max(decode, encode)` (phases are sequential, never summed).
/// The output capacity is counted exactly once and only for in-memory output:
/// file output streams through a counting sink and keeps no whole buffer.
/// The tiny-image native floor is `max(2P, min(32 MiB, 4P))`, so a 2x3 raster
/// is not charged a 32 MiB decoder workspace.
class _JmAdmission {
  const _JmAdmission(
      this.workingBytes, this.sinkCapBytes, this.encoderCapBytes, this.stage);
  final int workingBytes;
  final int sinkCapBytes;
  final int encoderCapBytes;
  final String stage;
}

/// The limits remain raw 64 MiB / work 128 MiB by default. No image is resized
/// to admit it. The configurable work ceiling is supplied per call (056);
/// [defaultWorkingBytes] is an alias kept for callers that want the old name.
class JmRecombineLimits {
  static const maximumEncodedBytes = 64 << 20;
  static const maximumWorkingBytes = 128 << 20;
  static const defaultWorkingBytes = maximumWorkingBytes;
  static final _maximumExactJsonInteger = BigInt.from(0x1fffffffffffff);

  static int admitEncodedBytes(int encodedBytes,
          {int ceilingBytes = defaultWorkingBytes}) =>
      _admit(encodedBytes, 1, 1, JmDownloadImageEncoding.losslessPng,
              includeDimensions: false,
              fileOutput: true,
              ceilingBytes: ceilingBytes)
          .workingBytes;

  static int admit({
    required int encodedBytes,
    required int width,
    required int height,
    JmDownloadImageEncoding encoding = JmDownloadImageEncoding.losslessPng,
    bool fileOutput = false,
    int ceilingBytes = defaultWorkingBytes,
  }) =>
      _admit(encodedBytes, width, height, encoding,
              fileOutput: fileOutput, ceilingBytes: ceilingBytes)
          .workingBytes;

  static BigInt _ceil(BigInt value, int divisor) =>
      (value + BigInt.from(divisor - 1)) ~/ BigInt.from(divisor);

  static BigInt _min(BigInt a, BigInt b) => a < b ? a : b;

  static _JmAdmission _admit(
      int encodedBytes, int width, int height, JmDownloadImageEncoding encoding,
      {bool includeDimensions = true,
      bool fileOutput = false,
      int ceilingBytes = defaultWorkingBytes}) {
    if (encodedBytes < 0 || width <= 0 || height <= 0) {
      throw ArgumentError('JM image byte length and dimensions are invalid');
    }
    final w = BigInt.from(width), h = BigInt.from(height);
    final pixels = w * h;
    final encodedCopies = BigInt.from(encodedBytes) * BigInt.two;
    // Engine raster, a bounded native decoder workspace, straight RGBA readback
    // and its transferable copy. The readback survives into the encode phase.
    final native = _max(pixels * BigInt.two,
        _min(BigInt.from(32 << 20), pixels * BigInt.from(4)));
    final decoding =
        encodedCopies + pixels * BigInt.from(8) + native + BigInt.from(1 << 20);
    // Hard PNG bound, identical to jmStreamingPngCapacity: zlib's documented
    // deflateBound for the default 6/8 settings, plus PNG/IDAT framing.
    final filtered = pixels * BigInt.from(4) + h;
    final deflate = filtered +
        (filtered >> 12) +
        (filtered >> 14) +
        (filtered >> 25) +
        BigInt.from(13);
    final pngCapacity =
        deflate + BigInt.from(57) + _ceil(deflate, 64 << 10) * BigInt.from(12);
    // One JPEG expansion bound shared by admission and the encoder's hard cap
    // (4.5 * P + 1 MiB, calibrated with at least ten percent headroom). It is
    // the larger of the PNG bound and the calibration bound: PNG's ~4.0 B/px
    // bound is below the measured 4.11 B/px JPEG noise worst case.
    final jpegCapacity = _max(pngCapacity,
        (pixels * BigInt.from(9)) ~/ BigInt.two + BigInt.from(1 << 20));
    final outputCapacity = encoding == JmDownloadImageEncoding.losslessPng
        ? pngCapacity
        : jpegCapacity;
    final scratch = encoding == JmDownloadImageEncoding.losslessPng
        ? (w * BigInt.from(4) + BigInt.one) * BigInt.two +
            BigInt.from(64 << 10) +
            BigInt.from(512 << 10)
        : w * BigInt.from(32) + BigInt.from(640 << 10);
    final encodingPeak = encodedCopies +
        pixels * BigInt.from(8) +
        (fileOutput ? BigInt.zero : outputCapacity) +
        scratch;
    final decodingDominates = decoding >= encodingPeak;
    final working = decodingDominates ? decoding : encodingPeak;
    final stage = decodingDominates ? 'decode' : 'encode';
    // The compressed-input cap and the working-memory ceiling are separate
    // contracts: only the latter can be raised by the 056 setting.
    if (encodedBytes > maximumEncodedBytes) {
      throw JmRecombineLimit('jm-recombine-budget',
          encodedBytes: encodedBytes,
          width: includeDimensions ? width : null,
          height: includeDimensions ? height : null,
          estimatedWorkingBytes:
              working <= _maximumExactJsonInteger ? working.toInt() : null,
          limitStage: 'input',
          encoding: encoding,
          ceilingBytes: ceilingBytes);
    }
    // Header dimensions are untrusted: only narrow after the BigInt comparison.
    if (working > BigInt.from(ceilingBytes)) {
      throw JmRecombineLimit('jm-recombine-budget',
          encodedBytes: encodedBytes,
          width: includeDimensions ? width : null,
          height: includeDimensions ? height : null,
          estimatedWorkingBytes:
              working <= _maximumExactJsonInteger ? working.toInt() : null,
          limitStage: stage,
          encoding: encoding,
          ceilingBytes: ceilingBytes);
    }
    if (encoding == JmDownloadImageEncoding.legacyJpeg &&
        (width > 65535 || height > 65535)) {
      throw JmRecombineLimit('jm-recombine-jpeg-dimensions',
          encodedBytes: encodedBytes,
          width: width,
          height: height,
          estimatedWorkingBytes: working.toInt(),
          limitStage: 'encode',
          encoding: encoding,
          ceilingBytes: ceilingBytes);
    }
    final encoderCap = outputCapacity.toInt();
    return _JmAdmission(
        working.toInt(), fileOutput ? 0 : encoderCap, encoderCap, stage);
  }

  static BigInt _max(BigInt a, BigInt b) => a > b ? a : b;
}

// Original JM algorithm: remainder rows belong entirely to the last block.
int _getSegmentationNum(String epsId, String scrambleID, String pictureName) {
  final scrambleId = int.parse(scrambleID), epsID = int.parse(epsId);
  if (epsID < scrambleId) return 0;
  if (epsID < 268850) return 10;
  final hash =
      md5.convert(utf8.encode(epsID.toString() + pictureName)).toString();
  final charCode = hash.codeUnitAt(hash.length - 1);
  return epsID > 421926 ? (charCode % 8) * 2 + 2 : (charCode % 10) * 2 + 2;
}

enum JmRecombineStage { queued, decoding, encoding, completed }

class _DecodedJm {
  const _DecodedJm(
      this.rgba,
      this.width,
      this.height,
      this.estimatedWorkingBytes,
      this.sinkCap,
      this.encoderCap,
      this.rssAfterReadback);
  final TransferableTypedData rgba;
  final int width, height, estimatedWorkingBytes;

  /// Admission capacity for an in-memory destination; zero for file output.
  final int sinkCap;

  /// Hard encoder cap. Always positive, including file output.
  final int encoderCap;
  final int rssAfterReadback;
}

// A successful reader may retain its abort signal for the lifetime of the
// provider. Its pending Future must not retain the completed ticket, raw input
// and encoded output. A bound method retains only this detachable binding.
class _JmAbortBinding {
  _JmAbortBinding(this._cancel);
  void Function()? _cancel;
  void onAborted(Object? _) => _cancel?.call();
  void release() => _cancel = null;
}

String _jmExtension(JmDownloadImageEncoding encoding) =>
    encoding == JmDownloadImageEncoding.legacyJpeg ? '.jpg' : '.png';

// JM 的 GIF 原本就不参与图块重组。按文件头识别，避免 URL 后缀或
// Content-Type 错标时进入静态编码链，丢失动画或被多帧检查拒绝。
bool _isOriginalJmGif(Uint8List bytes) =>
    bytes.length >= 6 &&
    bytes[0] == 0x47 &&
    bytes[1] == 0x49 &&
    bytes[2] == 0x46 &&
    bytes[3] == 0x38 &&
    (bytes[4] == 0x37 || bytes[4] == 0x39) &&
    bytes[5] == 0x61;

void _admitOriginalJmGif(
    Uint8List bytes, JmDownloadImageEncoding encoding, int ceilingBytes) {
  // 原样保存无需预留 raster/编码工作区，仍遵守独立的压缩输入上限。
  if (bytes.length > JmRecombineLimits.maximumEncodedBytes) {
    throw JmRecombineLimit('jm-recombine-budget',
        encodedBytes: bytes.length,
        limitStage: 'input',
        encoding: encoding,
        ceilingBytes: ceilingBytes);
  }
}

/// Counts bytes the worker actually hands to the staging file.
class _CountingFileSink implements Sink<List<int>> {
  _CountingFileSink(this._sink);
  final IOSink _sink;
  int length = 0;

  @override
  void add(List<int> data) {
    _sink.add(data);
    length += data.length;
  }

  @override
  void close() {}
}

/// Numeric-only per-page RSS sampling. Never contains a URL, account or name.
void _logJmRecombineMemory({
  required bool completed,
  required JmDownloadImageEncoding encoding,
  required int ceiling,
  int? estimate,
  int? rssAfterReadback,
  int? rssAfterEncode,
  String? reason,
  String? limitStage,
}) {
  LogManager.addLog(
      LogLevel.info,
      'JmRecombineMemory',
      jsonEncode({
        'completed': completed,
        'encoding': encoding.value,
        'ceiling': ceiling,
        if (estimate != null) 'estimate': estimate,
        if (rssAfterReadback != null) 'rssAfterReadback': rssAfterReadback,
        if (rssAfterEncode != null) 'rssAfterEncode': rssAfterEncode,
        'rssNow': ProcessInfo.currentRss,
        if (reason != null) 'reason': reason,
        if (limitStage != null) 'limitStage': limitStage,
      }));
}

// This closure captures only scalar metadata and a transferable pixel buffer.
// Isolate.run transfers the final result using Isolate.exit, without a second
// SendPort copy of the complete PNG/JPEG output.
Future<Uint8List> _encodeInWorker(
        _DecodedJm data, int segments, JmDownloadImageEncoding encoding) =>
    Isolate.run(
        () => encodeJmReorderedRgba(data.rgba.materialize().asUint8List(),
            width: data.width,
            height: data.height,
            segments: segments,
            encoding: encoding,
            maximumOutputBytes: data.sinkCap),
        debugName: 'JmRecombine');

/// Streams the encoder straight into [stagingPath]; no whole output is retained.
Future<int> _encodeToFileInWorker(_DecodedJm data, int segments,
        JmDownloadImageEncoding encoding, String stagingPath) =>
    Isolate.run(() async {
      final staging = File(stagingPath);
      staging.parent.createSync(recursive: true);
      final fileSink = staging.openWrite();
      final counter = _CountingFileSink(fileSink);
      try {
        encodeJmReorderedRgbaToSink(data.rgba.materialize().asUint8List(),
            width: data.width,
            height: data.height,
            segments: segments,
            encoding: encoding,
            maximumOutputBytes: data.encoderCap,
            output: counter);
        await fileSink.flush();
        await fileSink.close();
        return counter.length;
      } catch (_) {
        try {
          await fileSink.close();
        } catch (_) {}
        try {
          if (staging.existsSync()) staging.deleteSync();
        } catch (_) {}
        rethrow;
      }
    }, debugName: 'JmRecombineFile');

class JmRecombine {
  /// 阅读与下载共用的执行槽（方案 A）。
  ///
  /// ## 为什么从「固定 1 路串行」改成策略驱动
  ///
  /// 旧实现对每个任务预占**整个档位**（128/256 MiB），256 MiB 预算只够 1 张，
  /// 叠加 `maxConcurrent = 1` 就彻底串行：实测单张 386 ms，26 张约 10 秒。
  /// 现在每个任务只预占 [JmRecombineSchedulePolicy.perImageWorkingBytes]（128 MiB），
  /// 并发与预算由 [JmRecombineSchedulePolicy] 算出后交给调度器。
  ///
  /// ## 为什么是可变静态 + 重建
  ///
  /// 并发上限与预算是 `ImageWorkScheduler` 的 **final** 字段（公共设施，不改），
  /// 所以策略变更只能重建实例。重建时**进行中的任务不受影响**：旧实例继续把它
  /// 手上的任务跑完，它自己的预算也随任务结束归还；新任务落到新实例。
  /// 代价是切换策略那一段里可能短暂多占一份预算（旧实例的活跃任务 + 新实例的），
  /// 这是「不改公共调度器」能拿到的最小代价。
  ///
  /// ## 为什么下载真正跑的时候不再重建（重要）
  ///
  /// [setDownloadActive] 的语义是「让阅读侧让出配额」，但 `maxConcurrent` 是
  /// 实例级字段、分不清阅读与下载。下载在跑时重建实例并把并发减半，会把**下载
  /// 自己的**并发也砍掉一半，于是下载变慢 → 更长时间保持活跃 → 一直不放回，
  /// 死锁成「下载永远不会全速」。所以：下载开始时**不缩小**并发，只记下状态并
  /// 压低后续新实例的预算上限（给已经临时多开的那一路留空间）；下载结束时
  /// 再按策略重建，把并发恢复到满速。阅读侧的「减半」由
  /// [JmRecombineSchedulePolicy.resolveConcurrency] 中 `isReading + downloadActive`
  /// 的规则提供，供只关心阅读侧并发的调用方（设置页预测、未来的分车道）使用。
  static JmRecombineSchedulePolicy _policy =
      const JmRecombineSchedulePolicy();
  static bool _downloadActive = false;
  static bool _rebuilding = false;
  static ImageWorkScheduler _scheduler = _buildScheduler(_policy, false);
  static ImageWorkScheduler? _detachedScheduler;
  static int _sequence = 0;

  /// 同一时刻最多保留几代「已被替换、但可能还有任务在跑」的调度器。
  ///
  /// 旧实例不会被立刻丢弃：进行中的任务必须跑完、其预占也必须归还。但若用户
  /// 连续切换设置，无上限地保留会让每一代都带着自己的预算、叠加后反而超过
  /// 内存上限。超过上限时丢掉**最早**的一代：那一代手上若还有任务，它的预算与
  /// 活跃计数就不再计入观察视图（见 [schedulerGenerationCountForTesting]），
  /// 但任务本身仍会正常结束。
  static const _maximumDetachedSchedulers = 3;
  static final _detached = <ImageWorkScheduler>[];

  /// 单次重组最多再重试几次（固定两次 = 首次失败后最多再试 2 次）。
  ///
  /// 为什么固定两次：重组失败几乎都是解码/编码的瞬时抖动，重试一次能救回
  /// 绝大多数；连续两次都失败说明是确定性拒绝（尺寸、动画、预算），再多试只是
  /// 白烧 CPU。取消与预算拒绝**不重试**（重跑结果一样，且会拖延取消响应）。
  static const _retryLimit = 2;

  /// Test-only phase gates do not replace the production decoder/encoder.
  static Future<void> Function(JmRecombineStage, int)? stageHookForTesting;

  /// Test-only signal fired after the file worker is launched but before its
  /// output is awaited. Production leaves this null.
  static Future<void> Function()? fileEncodeStartedForTesting;

  static int get activeCountForTesting =>
      _scheduler.activeCount + (_detachedScheduler?.activeCount ?? 0);
  static int get reservedBytesForTesting =>
      _scheduler.reservedBytes + (_detachedScheduler?.reservedBytes ?? 0);
  static int get pendingCountForTesting =>
      _scheduler.pendingCount + (_detachedScheduler?.pendingCount ?? 0);
  static int get memoryBudgetBytesForTesting => _scheduler.memoryBudgetBytes;

  /// 测试用：当前调度器实例的并发上限（策略重建后应立刻反映新值）。
  static int get maxConcurrentForTesting => _scheduler.maxConcurrent;

  /// 测试用：当前仍被引用（可能还有任务在跑）的调度器代数。
  static int get schedulerGenerationCountForTesting => _detached.length + 1;

  /// 把设置槽里的策略 **同步**到调度器（幂等，策略没变就不重建）。
  ///
  /// 为什么单独给一个「读 appdata」的入口而不让调用方自己 `read` 再 `apply`：
  /// 接线点有三处（冷启动读设置 / 每次设置写回 / 设置页保存），任何一处漏了
  /// 「读」都可能把脏值带进预算。抽成一个函数后，接线点只负责调用它。
  ///
  /// 为什么只能由 UI/设置层调用、不能由本文件内部主动调：本文件刻意不 import
  /// `base.dart`，保持图片加载层对全局应用的依赖是「可选注入」而不是硬编码
  /// （测试与 headless 路径不该被迫建立 Appdata）。
  static void syncSchedulePolicyFromSettings() =>
      applySchedulePolicy(readJmRecombineSchedulePolicy(appdata.settings));

  /// 测试用：覆盖原生可用内存读数（`null` = 走真实
  /// [PicakeepImageEngine.availableMemoryBytes]）。
  ///
  /// 为什么需要：单元测试跑在不支持原生的宿主上，读数恒为 0，否则永远只能
  /// 测到「原生不可用」这一条分支。
  static int? availableMemoryBytesForTesting;

  /// 实测到的系统可用内存；原生不可用（Linux / 引擎未加载）时为 0。
  static int get availableMemoryBytes => availableMemoryBytesForTesting ??
      (PicakeepImageEngine.isAvailable
          ? PicakeepImageEngine.availableMemoryBytes
          : 0);

  /// 当前生效的策略（只读，供诊断与测试）。
  static JmRecombineSchedulePolicy get schedulePolicy => _policy;

  /// 当前是否已标记下载活跃。
  static bool get downloadActive => _downloadActive;

  /// 按策略构建一个调度器实例。
  ///
  /// [downloadActive] 由调用方显式传入而不是读静态字段：重建时要能区分
  /// 「按下载结束后的状态建」与「按当前状态建」，读字段会让顺序变得隐晦。
  ///
  /// 这里的并发**永远是阅读侧视角**（`isReading: true`）：本调度器是阅读与下载
  /// 共用的池（方案 A），而 `maxConcurrent` 是实例级、分不清调用方是谁。
  /// 「下载活跃时阅读让路」因此不能靠压实例并发来实现——那样会连下载自己的
  /// 并发一起砍半，形成「下载变慢 → 活跃期更长 → 永不恢复」的死锁。真正的让路
  /// 形态见 [setDownloadActive]。
  static ImageWorkScheduler _buildScheduler(
      JmRecombineSchedulePolicy policy, bool downloadActive) {
    final available = availableMemoryBytes;
    final concurrency = policy.resolveConcurrency(
      availableMemoryBytes: available,
      isReading: true,
      downloadActive: downloadActive,
    );
    final budget =
        policy.resolveMemoryBudgetBytes(availableMemoryBytes: available);
    final scheduler = ImageWorkScheduler(
      maxConcurrent: concurrency,
      // 排队上限保持 8：JM 页下载并发被夹在 7 以内（`_jmMaximumConcurrentDownloadPages`），
      // 留 1 个余量给阅读侧，避免 16 页突发时第 9 页拿到 `ImageWorkQueueExceeded`。
      maxExecutionPending: 8,
      memoryBudgetBytes: budget,
    );
    // 只在真有变化时记一行：`readSettings` 会在每次写回时重入 [_syncSchedule]，
    // 每帧都刷日志只会把有用的信息淹掉。
    final signature =
        '${policy.mode.value}/$concurrency/$budget/$downloadActive/$available';
    if (signature != _lastBuildSignature) {
      _lastBuildSignature = signature;
      Log.info(
          'JmRecombineSchedule',
          jsonEncode(<String, Object>{
            'mode': policy.mode.value,
            'maxConcurrent': concurrency,
            'budgetMiB': budget >> 20,
            'availableMiB': available > 0 ? available >> 20 : 0,
            'downloadActive': downloadActive,
          }));
    }
    return scheduler;
  }

  static String? _lastBuildSignature;

  /// 应用新的调度策略（设置变更时调用）。
  ///
  /// 进行中的任务不受影响（见 [_scheduler] 的注释）。本方法幂等：策略没变
  /// 就不重建，避免每帧/每次读设置都换实例。
  static void applySchedulePolicy(JmRecombineSchedulePolicy policy) {
    if (policy == _policy) return;
    _policy = policy;
    _replaceScheduler();
  }

  /// 标记 JM 下载任务的开始 / 结束。
  ///
  /// 语义见 [_scheduler] 的注释：**开始时把并发收回到「下载侧视角」的满速**
  /// （不缩小），只让后续新实例按 `downloadActive` 压预算上限，给已经临时多开
  /// 的那一路留空间；**结束时按策略重建**，把阅读侧配额放回满速。
  ///
  /// 为什么不是「下载开始就减半」：调度器的 `maxConcurrent` 是实例级的，
  /// 阅读与下载共用一个池，分不清是谁占的槽。若在下载活跃时直接把实例并发减半，
  /// 减掉的那一半里**有下载自己的份**——下载变慢 → 活跃期更长 → 一直不恢复，
  /// 最终死锁成「下载永远跑不满」。真正的「阅读让路」由
  /// [JmRecombineSchedulePolicy.resolveConcurrency] 的 `isReading + downloadActive`
  /// 规则提供，供只关心阅读侧并发的调用方使用。重复调用幂等。
  static void setDownloadActive(bool active) {
    if (_downloadActive == active) return;
    _downloadActive = active;
    _replaceScheduler();
  }

  /// 用当前 [_policy] 与 [_downloadActive] 重建实例，并把旧实例挂到
  /// [_detached]，等它把手上的任务跑完（见 [_maximumDetachedSchedulers]）。
  ///
  /// 旧实例**从不被取消**。重建每发生一次，旧实例手上的任务与预占就被并入一次
  /// 观察视图（[activeCountForTesting] 等取「当前实例 + 上一代」之和），
  /// 否则切换设置那一刻已经跑着的任务会从计数器里"消失"，测试再也看不见泄漏。
  static void _replaceScheduler() {
    if (_rebuilding) return;
    _rebuilding = true;
    try {
      _detached.add(_scheduler);
      while (_detached.length > _maximumDetachedSchedulers) {
        _detached.removeAt(0);
      }
      _detachedScheduler = _detached.isEmpty ? null : _detached.last;
      _scheduler = _buildScheduler(_policy, _downloadActive);
    } finally {
      _rebuilding = false;
    }
  }

  /// 测试用：强制按当前策略与可用内存读数重建调度器。
  ///
  /// `applySchedulePolicy` 是幂等的（策略没变就不重建），但测试经常需要「先改
  /// 可用内存读数、再沿用同一份策略重建」——幂等保护会把这种重建吃掉。
  static void rebuildSchedulerForTesting() => _replaceScheduler();

  /// 测试用：把策略、下载状态与调度器恢复到默认。
  ///
  /// 只在没有任务在跑时重置当前实例；有任务时**保留**它，否则测试里的预占
  /// 断言会读到 0 而掩盖泄漏。空闲的旧实例直接从观察视图里摘掉。
  static void resetScheduleForTesting() {
    availableMemoryBytesForTesting = null;
    _policy = const JmRecombineSchedulePolicy();
    _downloadActive = false;
    if (!_detachedSchedulerBusy(_scheduler)) {
      _scheduler = _buildScheduler(_policy, false);
    }
    _detached.removeWhere((scheduler) => !_detachedSchedulerBusy(scheduler));
    _detachedScheduler = _detached.isEmpty ? null : _detached.last;
  }

  static Future<void> _stage(JmRecombineStage stage, int estimate) async {
    await stageHookForTesting?.call(stage, estimate);
  }

  /// 这一代调度器手上还有没有活（任务或排队）。
  static bool _detachedSchedulerBusy(ImageWorkScheduler scheduler) =>
      scheduler.activeCount > 0 || scheduler.pendingCount > 0;

  /// 提交一次重组任务并等待结果。
  ///
  /// 为什么把 submit 抽成独立方法：重试需要**每次都重新 submit**（新的 ticket、
  /// 新的预占），而取消绑定（`_JmAbortBinding`）必须在每次尝试里各自释放，
  /// 内联进两处调用会让「重试」和「取消」的时序纠缠在一起。
  static Future<T> _runScheduled<T>({
    required String keyPrefix,
    required Future<T> Function(ImageWorkCancellation) run,
    required StreamImageAbortSignal? abortSignal,
  }) {
    final ticket = _scheduler.submit<T>(
        key: '$keyPrefix-${_sequence++}',
        priority: ImageWorkPriority.visible,
        // 单张预热额度：**不是**整个档位（见 perImageWorkingBytes 的注释）。
        estimatedBytes: JmRecombineSchedulePolicy.perImageWorkingBytes,
        run: run);
    final abortBinding =
        abortSignal == null ? null : _JmAbortBinding(ticket.cancel);
    if (abortSignal != null) {
      unawaited(abortSignal.aborted.then(abortBinding!.onAborted));
    }
    return ticket.future.whenComplete(() => abortBinding?.release());
  }

  /// 带固定重试地执行一次调度任务。
  ///
  /// **不重试**的两类：`ImageWorkCancelled`（用户/系统已放弃，重试只会拖慢取消，
  /// 且下一个任务本来就该跑）与 `ImageWorkBudgetExceeded`（重跑同样装不下，
  /// 是确定性拒绝）。另外 `abortSignal` 已取消时也不再重试。
  static Future<T> _withRetry<T>(
      Future<T> Function() body, StreamImageAbortSignal? abortSignal) async {
    for (var attempt = 0;; attempt++) {
      try {
        return await body();
      } catch (error) {
        if (error is ImageWorkCancelled ||
            error is ImageWorkBudgetExceeded ||
            abortSignal?.isAborted == true) {
          rethrow;
        }
        if (attempt >= _retryLimit) rethrow;
        Log.warning(
            'JmRecombine',
            '拼图还原失败，重试 ${attempt + 1}/$_retryLimit：${error.runtimeType}');
        // 线性退避：瞬时抖动（解码器瞬间内存压力、worker isolate 启动竞争）
        // 不会在 0 ms 内自愈，给一点喘息时间比立刻重排到队尾更有效。
        await Future<void>.delayed(Duration(milliseconds: 200 * (attempt + 1)));
      }
    }
  }

  static Future<({Uint8List bytes, String extension})> recombine(
    Uint8List imgData, {
    required String epsId,
    required String scrambleId,
    required String pictureName,
    String originalExtension = '.webp',
    JmDownloadImageEncoding encoding = JmDownloadImageEncoding.losslessPng,
    StreamImageAbortSignal? abortSignal,
    int maximumWorkingBytes = JmRecombineLimits.defaultWorkingBytes,
  }) async {
    if (abortSignal?.isAborted == true) throw const ImageWorkCancelled();
    if (_isOriginalJmGif(imgData)) {
      _admitOriginalJmGif(imgData, encoding, maximumWorkingBytes);
      return (bytes: imgData, extension: '.gif');
    }
    final segments = _getSegmentationNum(epsId, scrambleId, pictureName);
    if (segments <= 1) return (bytes: imgData, extension: originalExtension);
    try {
      JmRecombineLimits.admitEncodedBytes(imgData.length,
          ceilingBytes: maximumWorkingBytes);
      await _stage(JmRecombineStage.queued, maximumWorkingBytes);
      if (abortSignal?.isAborted == true) throw const ImageWorkCancelled();
      return await _withRetry(
          () => _runScheduled<({Uint8List bytes, String extension})>(
              keyPrefix: 'jm-recombine',
              abortSignal: abortSignal,
              run: (cancellation) async {
                cancellation.throwIfCancelled();
                final decoded = await _decodeToRgba(
                    imgData, encoding, false, cancellation,
                    ceilingBytes: maximumWorkingBytes);
                cancellation.throwIfCancelled();
                await _stage(
                    JmRecombineStage.encoding, decoded.estimatedWorkingBytes);
                cancellation.throwIfCancelled();
                Uint8List bytes;
                try {
                  bytes = await _encodeInWorker(decoded, segments, encoding);
                } on JmStreamingEncoderLimit {
                  throw JmRecombineLimit('jm-recombine-output-budget',
                      encodedBytes: imgData.length,
                      width: decoded.width,
                      height: decoded.height,
                      estimatedWorkingBytes: decoded.estimatedWorkingBytes,
                      limitStage: 'encode',
                      encoding: encoding,
                      ceilingBytes: maximumWorkingBytes);
                }
                cancellation.throwIfCancelled();
                _logJmRecombineMemory(
                    completed: true,
                    encoding: encoding,
                    ceiling: maximumWorkingBytes,
                    estimate: decoded.estimatedWorkingBytes,
                    rssAfterReadback: decoded.rssAfterReadback,
                    rssAfterEncode: ProcessInfo.currentRss);
                await _stage(
                    JmRecombineStage.completed, decoded.estimatedWorkingBytes);
                cancellation.throwIfCancelled();
                return (bytes: bytes, extension: _jmExtension(encoding));
              }),
          abortSignal);
    } on JmRecombineLimit catch (error) {
      _logJmRecombineMemory(
          completed: false,
          encoding: error.encoding ?? encoding,
          ceiling: error.maximumWorkingBytes,
          estimate: error.estimatedWorkingBytes,
          reason: error.reason,
          limitStage: error.limitStage);
      rethrow;
    } catch (error) {
      // Queue exhaustion, decoder workspace failures and other non-cancel
      // failures still deserve one numeric-only per-page record.
      if (error is! ImageWorkCancelled) {
        _logJmRecombineMemory(
            completed: false,
            encoding: encoding,
            ceiling: maximumWorkingBytes,
            reason: error.runtimeType.toString());
      }
      rethrow;
    }
  }

  /// File-output variant used by downloads: the worker opens [stagingPath] and
  /// streams the encoder into it. `segments <= 1` copies the original bytes and
  /// preserves the original extension, never inventing `.png`/`.jpg`.
  /// GIF 按实际文件头识别，保留原始字节与 `.gif` 后缀，不参与重排。
  static Future<({int length, String extension})> recombineToFile(
    Uint8List imgData, {
    required String epsId,
    required String scrambleId,
    required String pictureName,
    String originalExtension = '.webp',
    JmDownloadImageEncoding encoding = JmDownloadImageEncoding.losslessPng,
    StreamImageAbortSignal? abortSignal,
    required String stagingPath,
    int maximumWorkingBytes = JmRecombineLimits.defaultWorkingBytes,
  }) async {
    if (abortSignal?.isAborted == true) throw const ImageWorkCancelled();
    final staging = File(stagingPath);
    if (_isOriginalJmGif(imgData)) {
      _admitOriginalJmGif(imgData, encoding, maximumWorkingBytes);
      try {
        await staging.parent.create(recursive: true);
        if (abortSignal?.isAborted == true) throw const ImageWorkCancelled();
        await staging.writeAsBytes(imgData, flush: true);
        if (abortSignal?.isAborted == true) throw const ImageWorkCancelled();
        return (length: imgData.length, extension: '.gif');
      } catch (_) {
        // 等原始写入收口后清理，取消不能留下可被误认成完整页的半成品。
        try {
          if (await staging.exists()) await staging.delete();
        } catch (_) {}
        rethrow;
      }
    }
    final segments = _getSegmentationNum(epsId, scrambleId, pictureName);
    if (segments <= 1) {
      await staging.parent.create(recursive: true);
      await staging.writeAsBytes(imgData, flush: true);
      return (length: imgData.length, extension: originalExtension);
    }
    // A cancelled ticket future resolves before a running worker returns.
    // Track the worker's own settlement so staging is never deleted while it
    // is still being written.
    final settled = Completer<void>();
    var started = false;
    Future<void> settleAndClean() async {
      if (!started && !settled.isCompleted) settled.complete();
      await settled.future;
      try {
        if (await staging.exists()) await staging.delete();
      } catch (_) {}
    }

    try {
      JmRecombineLimits.admitEncodedBytes(imgData.length,
          ceilingBytes: maximumWorkingBytes);
      await _stage(JmRecombineStage.queued, maximumWorkingBytes);
      if (abortSignal?.isAborted == true) throw const ImageWorkCancelled();
      return await _withRetry(
          () => _runScheduled<({int length, String extension})>(
              keyPrefix: 'jm-recombine-file',
              abortSignal: abortSignal,
              run: (cancellation) async {
                started = true;
                try {
                  cancellation.throwIfCancelled();
                  final decoded = await _decodeToRgba(
                      imgData, encoding, true, cancellation,
                      ceilingBytes: maximumWorkingBytes);
                  cancellation.throwIfCancelled();
                  await _stage(JmRecombineStage.encoding,
                      decoded.estimatedWorkingBytes);
                  cancellation.throwIfCancelled();
                  int length;
                  final encodingFuture = _encodeToFileInWorker(
                      decoded, segments, encoding, stagingPath);
                  // Deterministic window for the cancellation test: the worker is
                  // already running, but its staging writes are not awaited yet.
                  await fileEncodeStartedForTesting?.call();
                  try {
                    length = await encodingFuture;
                  } on JmStreamingEncoderLimit {
                    throw JmRecombineLimit('jm-recombine-output-budget',
                        encodedBytes: imgData.length,
                        width: decoded.width,
                        height: decoded.height,
                        estimatedWorkingBytes: decoded.estimatedWorkingBytes,
                        limitStage: 'encode',
                        encoding: encoding,
                        ceilingBytes: maximumWorkingBytes);
                  }
                  cancellation.throwIfCancelled();
                  _logJmRecombineMemory(
                      completed: true,
                      encoding: encoding,
                      ceiling: maximumWorkingBytes,
                      estimate: decoded.estimatedWorkingBytes,
                      rssAfterReadback: decoded.rssAfterReadback,
                      rssAfterEncode: ProcessInfo.currentRss);
                  await _stage(JmRecombineStage.completed,
                      decoded.estimatedWorkingBytes);
                  cancellation.throwIfCancelled();
                  return (length: length, extension: _jmExtension(encoding));
                } finally {
                  if (!settled.isCompleted) settled.complete();
                }
              }),
          abortSignal);
    } on JmRecombineLimit catch (error) {
      await settleAndClean();
      _logJmRecombineMemory(
          completed: false,
          encoding: error.encoding ?? encoding,
          ceiling: error.maximumWorkingBytes,
          estimate: error.estimatedWorkingBytes,
          reason: error.reason,
          limitStage: error.limitStage);
      rethrow;
    } catch (error) {
      await settleAndClean();
      if (error is! ImageWorkCancelled) {
        _logJmRecombineMemory(
            completed: false,
            encoding: encoding,
            ceiling: maximumWorkingBytes,
            reason: error.runtimeType.toString());
      }
      rethrow;
    }
  }

  static Future<_DecodedJm> _decodeToRgba(
      Uint8List source,
      JmDownloadImageEncoding encoding,
      bool fileOutput,
      ImageWorkCancellation cancellation,
      {int ceilingBytes = JmRecombineLimits.defaultWorkingBytes}) async {
    cancellation.throwIfCancelled();
    final buffer = await ui.ImmutableBuffer.fromUint8List(source);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      cancellation.throwIfCancelled();
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      cancellation.throwIfCancelled();
      final admission = JmRecombineLimits._admit(
          source.length, descriptor.width, descriptor.height, encoding,
          fileOutput: fileOutput, ceilingBytes: ceilingBytes);
      await _stage(JmRecombineStage.decoding, admission.workingBytes);
      cancellation.throwIfCancelled();
      codec = await descriptor.instantiateCodec();
      cancellation.throwIfCancelled();
      if (codec.frameCount > 1) {
        throw JmRecombineLimit('jm-recombine-animation',
            encodedBytes: source.length,
            width: descriptor.width,
            height: descriptor.height,
            estimatedWorkingBytes: admission.workingBytes,
            limitStage: 'decode',
            encoding: encoding,
            ceilingBytes: ceilingBytes);
      }
      image = (await codec.getNextFrame()).image;
      cancellation.throwIfCancelled();
      final width = image.width, height = image.height;
      // PNG and package:image consume straight RGBA; premultiplied rawRgba
      // would darken semi-transparent pixels when the saved file is displayed.
      final byteData =
          await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
      cancellation.throwIfCancelled();
      if (byteData == null) throw StateError('JM pixel readback failed');
      // Release the engine raster before building the transferable copy so the
      // readback and the raster never overlap with the transfer buffer.
      image.dispose();
      image = null;
      final rssAfterReadback = ProcessInfo.currentRss;
      return _DecodedJm(
          TransferableTypedData.fromList([
            byteData.buffer
                .asUint8List(byteData.offsetInBytes, byteData.lengthInBytes)
          ]),
          width,
          height,
          admission.workingBytes,
          admission.sinkCapBytes,
          admission.encoderCapBytes,
          rssAfterReadback);
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }
}
