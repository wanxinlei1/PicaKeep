/// 078 §P1-3：迁移哈希基准与"截断/半写/位翻转可区分性"验证（**只评估，不替换**）。
///
/// ## 用法
///
/// ```text
/// dart run tool/bench/xxh3_bench.dart --generate 268435456 build/bench/1gb.bin
/// dart run tool/bench/xxh3_bench.dart build/bench/1gb.bin
/// ```
///
/// ## 为什么主工作树里只有 SHA-256
///
/// `xxh3` **不在** `pubspec.yaml`（生产与 dev 都没有）：078 §P1-3 明确"依赖只加在
/// 临时副本/独立工作树"。所以本文件在主工作树里只跑 SHA-256 侧；xxh3 侧走
/// [runXxh3] 这个 seam —— 临时副本里把它换成真实调用即可，其余代码
/// （chunk 口径、预热、可区分性语料）完全复用，两边结果才可比。
///
/// 临时副本的最小改动：
/// 1. `pubspec.yaml` 的 `dev_dependencies` 加 `xxh3`（**不合并回主工作树**）；
/// 2. 顶部加 `import 'package:xxh3/xxh3.dart' as xxh3;`；
/// 3. 把 [runXxh3] 的 `throw UnsupportedError(...)` 换成流式调用
///    （若该包不支持流式，记录后改用一次性 API，并注明 1 GB 内存代价）。
///
/// ## 判据（写进回写，不要只贴数字）
///
/// 只有 **A10 上 xxh3 中位数 ≥ 2× SHA-256**、截断/半写/位翻转可区分性全部通过、
/// 且用户明确接受 64 位非密码学哈希的强度差异，才另开计划替换；否则保持 SHA-256。
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

const int _chunkBytes = 1024 * 1024; // 1 MiB，与 073/075 的口径一致
const int _warmupRuns = 3;
const int _measuredRuns = 3;

Future<void> main(List<String> args) async {
  if (args.length >= 3 && args.first == '--generate') {
    final bytes = int.tryParse(args[1]) ?? 0;
    if (bytes <= 0) {
      stderr.writeln('--generate 需要正整数字节数');
      exitCode = 2;
      return;
    }
    await _generate(File(args[2]), bytes);
    return;
  }
  if (args.isEmpty) {
    stderr.writeln('用法：dart run tool/bench/xxh3_bench.dart <FILE>');
    exitCode = 2;
    return;
  }
  final file = File(args.first);
  if (!await file.exists()) {
    stderr.writeln('文件不存在：${file.path}');
    exitCode = 2;
    return;
  }
  final size = await file.length();
  stdout.writeln('文件：${file.path}');
  stdout.writeln('大小：$size 字节（${_mb(size).toStringAsFixed(1)} MiB）');
  stdout.writeln(
      'chunk：$_chunkBytes 字节；预热 $_warmupRuns 次，正式 $_measuredRuns 次');
  stdout.writeln('');

  final sha = await _benchmark('SHA-256', size, () => _sha256Stream(file));
  stdout.writeln('');
  stdout.writeln('算法 | chunk | 中位数(ms) | MB/s | digest');
  stdout.writeln('--- | --- | --- | --- | ---');
  stdout.writeln('SHA-256 | $_chunkBytes | ${sha.medianMs.toStringAsFixed(1)} | '
      '${sha.megabytesPerSecond.toStringAsFixed(1)} | ${sha.digest}');
  try {
    final xxh = await _benchmark('xxh3', size, () => runXxh3(file));
    stdout.writeln('xxh3 | $_chunkBytes | ${xxh.medianMs.toStringAsFixed(1)} | '
        '${xxh.megabytesPerSecond.toStringAsFixed(1)} | ${xxh.digest}');
    stdout.writeln('');
    stdout.writeln('倍率（SHA-256 / xxh3）：'
        '${(sha.medianMs / xxh.medianMs).toStringAsFixed(2)}×');
  } on UnsupportedError catch (e) {
    stdout.writeln('xxh3 | - | 未测 | 未测 | ${e.message}');
  }

  stdout.writeln('');
  stdout.writeln('== 截断 / 半写 / 位翻转可区分性（SHA-256）==');
  final baseline = await _sha256Stream(file);
  final half = math.max(1, size ~/ 2);
  final checks = <String, bool>{};

  checks['截断到 $half 字节'] = await _prefixDigest(file, half) != baseline;
  final halfPlusOne = math.min(size, half + 1);
  checks['截断到 $halfPlusOne 字节'] =
      await _prefixDigest(file, halfPlusOne) != baseline;

  for (final ratio in <double>[0.25, 0.5, 0.75]) {
    final bytes = math.max(1, (size * ratio).floor());
    checks['半写 ${(ratio * 100).round()}%（$bytes 字节）'] =
        await _prefixDigest(file, bytes) != baseline;
  }

  checks['中段位翻转'] = await _bitFlipDigest(file, size ~/ 2) != baseline;
  checks['末段位翻转'] =
      await _bitFlipDigest(file, math.max(0, size - 1)) != baseline;

  checks['64 KiB 与 1 MiB chunk 结果一致'] =
      await _sha256Stream(file, chunkBytes: 64 * 1024) == baseline;

  for (final entry in checks.entries) {
    stdout.writeln('${entry.value ? 'PASS' : 'FAIL'} | ${entry.key}');
  }
  stdout.writeln('');
  final allPassed = checks.values.every((value) => value);
  stdout.writeln(allPassed
      ? '结论：可区分性全部通过（只证明可区分，不证明碰撞概率相同）'
      : '结论：存在不可区分项，不能作为替换依据');
}

/// xxh3 侧的 seam。主工作树里没有该依赖，所以默认抛 [UnsupportedError]。
///
/// 临时副本里替换为真实实现（流式优先；只有一次性 API 时注明内存代价）。
Future<String> runXxh3(File file) async {
  throw UnsupportedError('未引入 xxh3 依赖（078 P1-3 只在临时副本评估）');
}

class _BenchResult {
  const _BenchResult({
    required this.medianMs,
    required this.megabytesPerSecond,
    required this.digest,
  });

  final double medianMs;
  final double megabytesPerSecond;
  final String digest;
}

Future<_BenchResult> _benchmark(
  String label,
  int size,
  Future<String> Function() run,
) async {
  for (var i = 0; i < _warmupRuns; i++) {
    await run();
  }
  final durations = <int>[];
  var digest = '';
  for (var i = 0; i < _measuredRuns; i++) {
    final watch = Stopwatch()..start();
    digest = await run();
    watch.stop();
    durations.add(watch.elapsedMilliseconds);
  }
  durations.sort();
  final median = durations[durations.length ~/ 2].toDouble();
  final mbps = median <= 0 ? 0.0 : _mb(size) / (median / 1000);
  stdout.writeln('$label：3 次耗时 $durations ms，'
      '中位数 ${median.toStringAsFixed(1)} ms，${mbps.toStringAsFixed(1)} MB/s');
  return _BenchResult(medianMs: median, megabytesPerSecond: mbps, digest: digest);
}

/// 收集 `startChunkedConversion` 产出的 digest。
class _DigestSink implements Sink<Digest> {
  final List<Digest> events = <Digest>[];

  @override
  void add(Digest data) => events.add(data);

  @override
  void close() {}
}

Future<String> _sha256Stream(File file, {int chunkBytes = _chunkBytes}) async {
  final sink = _DigestSink();
  final input = sha256.startChunkedConversion(sink);
  await for (final chunk in file.openRead().transform(_Chunker(chunkBytes))) {
    input.add(chunk);
  }
  input.close();
  return sink.events.single.toString();
}

Future<String> _prefixDigest(File file, int bytes) async {
  final sink = _DigestSink();
  final input = sha256.startChunkedConversion(sink);
  var remaining = bytes;
  await for (final chunk in file.openRead().transform(const _Chunker(_chunkBytes))) {
    if (remaining <= 0) break;
    final take = math.min(remaining, chunk.length);
    input.add(Uint8List.sublistView(chunk, 0, take));
    remaining -= take;
  }
  input.close();
  return sink.events.single.toString();
}

Future<String> _bitFlipDigest(File file, int offset) async {
  final sink = _DigestSink();
  final input = sha256.startChunkedConversion(sink);
  var position = 0;
  await for (final chunk in file.openRead().transform(const _Chunker(_chunkBytes))) {
    if (offset >= position && offset < position + chunk.length) {
      final copy = Uint8List.fromList(chunk);
      final index = offset - position;
      copy[index] = copy[index] ^ 0x01; // 翻转 1 bit
      input.add(copy);
    } else {
      input.add(chunk);
    }
    position += chunk.length;
  }
  input.close();
  return sink.events.single.toString();
}

Future<void> _generate(File file, int bytes) async {
  await file.parent.create(recursive: true);
  final sink = file.openWrite();
  final random = math.Random(78);
  final block = Uint8List(_chunkBytes);
  var written = 0;
  while (written < bytes) {
    for (var i = 0; i < block.length; i++) {
      block[i] = random.nextInt(256);
    }
    final take = math.min(block.length, bytes - written);
    sink.add(
        take == block.length ? block : Uint8List.sublistView(block, 0, take));
    written += take;
  }
  await sink.close();
  stdout.writeln('已生成 $bytes 字节：${file.path}');
}

double _mb(int bytes) => bytes / (1024 * 1024);

/// 把字节流切成固定大小（`openRead` 默认 64 KiB，基准要固定 chunk）。
class _Chunker extends StreamTransformerBase<List<int>, Uint8List> {
  const _Chunker(this.size);

  final int size;

  @override
  Stream<Uint8List> bind(Stream<List<int>> stream) async* {
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      buffer.add(chunk);
      var length = buffer.length;
      while (length >= size) {
        final all = buffer.takeBytes();
        var offset = 0;
        while (offset + size <= all.length) {
          yield Uint8List.sublistView(all, offset, offset + size);
          offset += size;
        }
        if (offset < all.length) {
          buffer.add(Uint8List.sublistView(all, offset));
        }
        length = buffer.length;
      }
    }
    if (buffer.length > 0) {
      yield buffer.takeBytes();
    }
  }
}
