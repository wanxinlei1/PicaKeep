/// 097 诊断用：真机上把「复制引擎」从迁移链路里切出来，5 组实现对照。
///
/// **不是测试、不进生产**：本文件只作为 `flutter build apk --profile -t` 的
/// 临时入口。生产入口仍是 `lib/main.dart`，本文件不被任何 `lib/` 代码引用，
/// 也不改任何 `lib/` 代码。
///
/// 构建/运行（只允许 profile）：
/// ```text
/// flutter build apk --profile --target-platform android-arm64 `
///   -t tool/bench/copy_raw_bench.dart
/// adb -s 192.168.5.33:5555 install -r build/app/outputs/flutter-apk/app-profile.apk
/// adb -s 192.168.5.33:5555 shell am start -n shiki.picakeep/.MainActivity
/// ```
///
/// ## 5 组（4 并发 × 每组 3 次，组间 sync + 静置 ≥20 s）
///
/// | 组 | 实现 | 目的 |
/// |---|---|---|
/// | g1 | `readInto` 64 KiB，**每文件新分配 buffer** | 现状基线 |
/// | g2 | `readInto` 512 KiB，**每 worker 一个 buffer、任务内复用** | 排除 GC churn |
/// | g3 | `read(n)` 512 KiB（TwinTrack 方式，每次 `read` 新分配） | 验证 read vs readInto |
/// | g4 | `File.copy`（走生产 `copyFileWithProgress(onBytes: null)` 分支） | 内核上限 |
/// | g5 | 现状但**跳过 `source.length()`** | 隔离 1070 次 stat |
///
/// ### 与任务书的一处刻意偏离（必须读）
/// 任务书写的是「全任务共享**一个** buffer」。4 个 worker 是同一 isolate 里的
/// 并发 Future，`readInto` 与 `writeFrom` 之间隔着 await：若 4 个 worker 共用
/// 同一个 `Uint8List`，B 的 `readInto` 会在 A 的 `writeFrom` 之前覆盖同一块内存
/// ⇒ **数据竞争、内容会被写错**（长度仍然对，只有内容校验能抓到）。
/// 因此 g2 实现为「**每 worker 一个 512 KiB buffer，任务内复用**」：
/// 分配次数从 1070 降到 4，GC churn 这个变量照样被消掉，同时不制造内容损坏。
///
/// ## 插桩
/// 逐次累计 `readInto`/`read` 与 `writeFrom` 的**调用次数与耗时**，另拆出
/// `source.length()`（路径 stat）、`open`、`Uint8List` 分配、句柄 fstat、close。
/// 计时用同一个 `Stopwatch` 反复 `reset()`（不新建对象），单次开销约百纳秒。
/// 4 个 worker 的耗时是**累加和**（同 092 的 `verify` 口径），对照 `4 × 墙钟`
/// 可以自检「插桩是否把时间账记全了」。
///
/// ## 口径
/// `mib_per_s = 实际写出字节 ÷ 复制墙钟`，只含 4 个 worker 的复制区间，
/// **不含**目录预建、内容校验、`sync`、静置。与迁移日志的 `copy=` 不同口径
/// （后者含 `_verifyCopied` 重叠）。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:picakeep/foundation/file_copy_progress.dart';

const String kSrcRoot = String.fromEnvironment(
  'BENCH_SRC',
  defaultValue: '/storage/emulated/0/1/pica/_io/master',
);
const String kDstRoot = String.fromEnvironment(
  'BENCH_DST',
  defaultValue: '/storage/emulated/0/1/pica/_io/bench097',
);
const String kResultPath = String.fromEnvironment(
  'BENCH_OUT',
  defaultValue: '/storage/emulated/0/1/pica/_io/bench097.jsonl',
);
const int kWorkers = 4;
const int kIdleSeconds = 20;
const int kChunk64 = 64 * 1024;
const int kChunk512 = 512 * 1024;

/// 补充轮用：只跑指定组（逗号分隔）、只跑指定轮数。默认跑全部 5 组 × 3 轮。
///
/// **正式统计只认默认参数那一次构建的 15 轮**；这两个开关只用于「内容完整性
/// 复验」这类不参与统计的补充轮（例如单跑 g2 再逐字节比对 master）。
const String kGroupsSel =
    String.fromEnvironment('BENCH_GROUPS', defaultValue: '1,2,3,4,5');
const int kRoundsSel = int.fromEnvironment('BENCH_ROUNDS', defaultValue: 3);

/// 补充轮用：把**选中的组**按轮次轮转起点（拉丁方），默认关闭。
///
/// 正式 15 轮必须为 false —— 它们的位置表写在 [kOrder] 里，不能被这里改写。
/// 只在「2×2 补充矩阵」这类自定义组集合上开，用来抵消位次偏差。
const bool kRotateSel = bool.fromEnvironment('BENCH_ROTATE');

/// 三次的组序：正序 → 起点轮转 2 位 → 起点轮转 4 位。
///
/// **关于「ABBA」**：严格 ABBA 需要 4 轮（A B B A），本轮任务固定「每组 3 次」，
/// 数学上做不出来。这里取 094/096 用过的「块内轮换起始组合」同一套做法：
/// 每轮整体轮转起点，使**每一组在 3 轮里落在 3 个不同位次**，且都至少各有
/// 一次在前段、一次在后段，抵消固定位次偏差与单调漂移。
///
/// 位置表（轮1 / 轮2 / 轮3）：
/// - g1：1 / 4 / 2　g2：2 / 5 / 3　g3：3 / 1 / 4　g4：4 / 2 / 5　g5：5 / 3 / 1
///
/// 这张表就是**正式 15 轮实际跑过的顺序**，不要改（改了就对不上原始数据）。
/// 补充组 6 不进这张表：需要时由 [main] 追加到每轮末尾，因此 g1–g5 的位次
/// 在任何情况下都不变。
const List<List<int>> kOrder = <List<int>>[
  <int>[1, 2, 3, 4, 5],
  <int>[4, 5, 1, 2, 3],
  <int>[2, 3, 4, 5, 1],
];

enum _Kind { readInto, readAlloc, fileCopy }

enum _BufferMode { perFile, perWorker, none }

class _Group {
  const _Group(
    this.id,
    this.name,
    this.kind, {
    this.chunk = 0,
    this.bufferMode = _BufferMode.none,
    this.skipStat = false,
  });

  final int id;
  final String name;
  final _Kind kind;
  final int chunk;
  final _BufferMode bufferMode;
  final bool skipStat;
}

const List<_Group> _kGroups = <_Group>[
  _Group(1, 'g1_readinto64_perfile', _Kind.readInto,
      chunk: kChunk64, bufferMode: _BufferMode.perFile),
  _Group(2, 'g2_readinto512_workerbuf', _Kind.readInto,
      chunk: kChunk512, bufferMode: _BufferMode.perWorker),
  _Group(3, 'g3_read512_alloc', _Kind.readAlloc, chunk: kChunk512),
  _Group(4, 'g4_filecopy', _Kind.fileCopy),
  _Group(5, 'g5_readinto64_nostat', _Kind.readInto,
      chunk: kChunk64, bufferMode: _BufferMode.perFile, skipStat: true),
  // 补充组（**不参与正式 15 轮统计**，默认不跑，靠 BENCH_GROUPS=6 显式开启）：
  // 与 g2 只差块大小（64 KiB vs 512 KiB），buffer 策略完全相同（每 worker 复用）。
  // 用来把「块大小」与「buffer 分配策略」这两个变量彻底拆开 —— 正式 5 组里
  // 没有任何一组能做到这一点（g1→g2 同时动了块大小和分配策略）。
  _Group(6, 'g6_readinto64_workerbuf', _Kind.readInto,
      chunk: kChunk64, bufferMode: _BufferMode.perWorker),
  // 补充组 7：**512 KiB + 每文件新分配**，与 g1 只差块大小、与 g2 只差分配策略。
  // 这就是 092/096 当年测的那个「512 KiB」配置（生产 `copyFileWithProgress`
  // 每文件 `Uint8List(effectiveCopyChunkBytes())`）。补上它，2×2 矩阵才闭合：
  //        每文件分配      每 worker 复用
  //  64K   g1              g6
  //  512K  g7              g2
  _Group(7, 'g7_readinto512_perfile', _Kind.readInto,
      chunk: kChunk512, bufferMode: _BufferMode.perFile),
];

class _Entry {
  const _Entry(this.file, this.rel);

  final File file;
  final String rel;
}

class _Counters {
  int readCalls = 0;
  int readUs = 0;
  int writeCalls = 0;
  int writeUs = 0;
  int statUs = 0;
  int openUs = 0;
  int allocUs = 0;
  int fstatUs = 0;
  int closeUs = 0;
  int bytes = 0;
  int files = 0;
  int failures = 0;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final startedAt = DateTime.now();
  try {
    final entries = <_Entry>[];
    await for (final e
        in Directory(kSrcRoot).list(recursive: true, followLinks: false)) {
      if (e is File) {
        entries.add(_Entry(e, e.path.substring(kSrcRoot.length + 1)));
      }
    }
    entries.sort((a, b) => a.rel.compareTo(b.rel));
    var totalBytes = 0;
    final buckets = <String, List<int>>{
      '<64KiB': <int>[0, 0],
      '64K-256K': <int>[0, 0],
      '256K-1M': <int>[0, 0],
      '1M-4M': <int>[0, 0],
      '>=4M': <int>[0, 0],
    };
    final dirs = <String>{};
    for (final e in entries) {
      final len = e.file.lengthSync();
      totalBytes += len;
      final k = len < 64 * 1024
          ? '<64KiB'
          : len < 256 * 1024
              ? '64K-256K'
              : len < 1024 * 1024
                  ? '256K-1M'
                  : len < 4 * 1024 * 1024
                      ? '1M-4M'
                      : '>=4M';
      buckets[k]![0]++;
      buckets[k]![1] += len;
      final slash = e.rel.lastIndexOf('/');
      if (slash > 0) {
        dirs.add(e.rel.substring(0, slash));
      }
    }
    _emit(<String, Object?>{
      'event': 'inventory',
      'files': entries.length,
      'bytes': totalBytes,
      'dirs': dirs.length,
      'workers': kWorkers,
      'idle_s': kIdleSeconds,
      'order': kOrder,
      'size_buckets': buckets,
      'started': startedAt.toIso8601String(),
    });

    final sel = kGroupsSel
        .split(',')
        .map((s) => int.tryParse(s.trim()) ?? 0)
        .where((i) => i >= 1 && i <= _kGroups.length)
        .toSet();
    for (var round = 0; round < kOrder.length && round < kRoundsSel; round++) {
      // 补充组追加进每轮序列（见 kOrder 注释）：只在显式选中时才出现。
      // 位置按轮次交替（末尾 / 开头 / 末尾），使补充组与正式组形成 A-B / B-A / A-B
      // 的配对，抵消"永远排在后面"带来的系统性偏差。
      var seq = <int>[
        if (sel.contains(6) && round.isOdd) 6,
        ...kOrder[round],
        if (sel.contains(6) && round.isEven) 6,
        if (sel.contains(7)) 7,
      ];
      if (kRotateSel) {
        // 自定义组集合的拉丁方：只保留选中的组，再按轮次整体旋转起点。
        final picked = seq.where(sel.contains).toList();
        if (picked.isNotEmpty) {
          final shift = round % picked.length;
          seq = <int>[
            ...picked.sublist(shift),
            ...picked.sublist(0, shift),
          ];
        }
      }
      for (var pos = 0; pos < seq.length; pos++) {
        final g = _kGroups[seq[pos] - 1];
        if (!sel.contains(g.id)) {
          continue;
        }
        await _runGroup(g, round + 1, pos + 1, entries, dirs, totalBytes);
      }
    }
    _emit(<String, Object?>{'event': 'done'});
  } catch (e, st) {
    _emit(<String, Object?>{'event': 'fatal', 'error': '$e', 'stack': '$st'});
  }
  await Future<void>.delayed(const Duration(milliseconds: 300));
  exit(0);
}

Future<void> _runGroup(
  _Group g,
  int round,
  int pos,
  List<_Entry> entries,
  Set<String> dirs,
  int totalBytes,
) async {
  // 每组前清目标目录（同一个 dst，逐轮重建；不累积占盘、不给下一轮留脏页）。
  final prep = Stopwatch()..start();
  final dir = Directory(kDstRoot);
  if (await dir.exists()) {
    await dir.delete(recursive: true);
  }
  await dir.create(recursive: true);
  for (final d in dirs) {
    await Directory('$kDstRoot/$d').create(recursive: true);
  }
  prep.stop();
  // 清场：先把上一轮的脏页推下去，再静置，避免 writeback 抖进本轮计时。
  await _sync();
  await Future<void>.delayed(const Duration(seconds: kIdleSeconds));

  final c = _Counters();
  var next = 0;
  final wall = Stopwatch()..start();

  Future<void> worker() async {
    // g2：每 worker 一个 buffer，任务内复用（见文件头「刻意偏离」）。
    final workerBuf =
        g.bufferMode == _BufferMode.perWorker ? Uint8List(g.chunk) : null;
    while (true) {
      final i = next++;
      if (i >= entries.length) {
        return;
      }
      final e = entries[i];
      try {
        await _copyOne(g, e, '$kDstRoot/${e.rel}', c, workerBuf);
        c.files++;
      } catch (_) {
        c.failures++;
      }
    }
  }

  await Future.wait(<Future<void>>[
    for (var i = 0; i < kWorkers; i++) worker(),
  ]);
  wall.stop();

  final syncSw = Stopwatch()..start();
  await _sync();
  syncSw.stop();

  final verify = await _verify(entries, kDstRoot);

  final ms = wall.elapsedMicroseconds / 1000.0;
  final mibPerS = c.bytes / 1048576 / (ms / 1000);
  _emit(<String, Object?>{
    'event': 'run',
    'group': g.id,
    'mode': g.name,
    'round': round,
    'pos': pos,
    'workers': kWorkers,
    'chunk': g.chunk,
    'skip_stat': g.skipStat,
    'files': c.files,
    'failures': c.failures,
    'bytes': c.bytes,
    'expected_bytes': totalBytes,
    'ms': double.parse(ms.toStringAsFixed(1)),
    'mib_per_s': double.parse(mibPerS.toStringAsFixed(2)),
    'mb_per_s':
        double.parse((c.bytes / 1000000 / (ms / 1000)).toStringAsFixed(2)),
    'read_calls': c.readCalls,
    'read_ms': double.parse((c.readUs / 1000).toStringAsFixed(1)),
    'write_calls': c.writeCalls,
    'write_ms': double.parse((c.writeUs / 1000).toStringAsFixed(1)),
    'stat_ms': double.parse((c.statUs / 1000).toStringAsFixed(1)),
    'open_ms': double.parse((c.openUs / 1000).toStringAsFixed(1)),
    'alloc_ms': double.parse((c.allocUs / 1000).toStringAsFixed(1)),
    'fstat_ms': double.parse((c.fstatUs / 1000).toStringAsFixed(1)),
    'close_ms': double.parse((c.closeUs / 1000).toStringAsFixed(1)),
    'worker_ms': double.parse((ms * kWorkers).toStringAsFixed(1)),
    'prep_ms':
        double.parse((prep.elapsedMicroseconds / 1000).toStringAsFixed(1)),
    'sync_ms':
        double.parse((syncSw.elapsedMicroseconds / 1000).toStringAsFixed(1)),
    'verify_ms': double.parse((verify.us / 1000).toStringAsFixed(1)),
    'verify_files': verify.files,
    'verify_bytes': verify.bytes,
    'verify_bad': verify.bad,
    'verify_ok': verify.ok,
    'at': DateTime.now().toIso8601String(),
  });
}

Future<void> _copyOne(
  _Group g,
  _Entry e,
  String dstPath,
  _Counters c,
  Uint8List? workerBuf,
) async {
  final sw = Stopwatch()..start();
  if (g.kind == _Kind.fileCopy) {
    // 生产分支原文：onBytes == null ⇒ source.length() + File.copy（内核路径）。
    final n = await copyFileWithProgress(e.file, dstPath, onBytes: null);
    c.bytes += n;
    return;
  }

  if (!g.skipStat) {
    await e.file.length();
    c.statUs += sw.elapsedMicroseconds;
  }
  sw.reset();
  final input = await e.file.open();
  final output = await File(dstPath).open(mode: FileMode.write);
  c.openUs += sw.elapsedMicroseconds;

  sw.reset();
  final buffer =
      g.bufferMode == _BufferMode.perWorker ? workerBuf! : Uint8List(g.chunk);
  c.allocUs += sw.elapsedMicroseconds;

  var written = 0;
  if (g.kind == _Kind.readAlloc) {
    while (true) {
      sw.reset();
      final chunk = await input.read(g.chunk);
      c.readUs += sw.elapsedMicroseconds;
      c.readCalls++;
      if (chunk.isEmpty) {
        break;
      }
      sw.reset();
      await output.writeFrom(chunk, 0, chunk.length);
      c.writeUs += sw.elapsedMicroseconds;
      c.writeCalls++;
      written += chunk.length;
    }
  } else {
    while (true) {
      sw.reset();
      final n = await input.readInto(buffer);
      c.readUs += sw.elapsedMicroseconds;
      c.readCalls++;
      if (n == 0) {
        break;
      }
      sw.reset();
      await output.writeFrom(buffer, 0, n);
      c.writeUs += sw.elapsedMicroseconds;
      c.writeCalls++;
      written += n;
    }
  }

  sw.reset();
  final handleLength = await output.length();
  c.fstatUs += sw.elapsedMicroseconds;

  sw.reset();
  try {
    await output.close();
  } finally {
    await input.close();
  }
  c.closeUs += sw.elapsedMicroseconds;

  if (handleLength != written) {
    throw FileSystemException(
      '复制后长度不一致：写出 $written，实际 $handleLength',
      dstPath,
    );
  }
  c.bytes += written;
}

Future<void> _sync() async {
  try {
    await Process.run('/system/bin/sync', const <String>[]);
  } catch (_) {
    // 忽略：sync 失败不该把一轮测量判死。
  }
}

Future<({bool ok, int files, int bytes, int bad, int us})> _verify(
  List<_Entry> entries,
  String dst,
) async {
  final sw = Stopwatch()..start();
  var files = 0;
  var bytes = 0;
  var bad = 0;
  for (final e in entries) {
    final target = File('$dst/${e.rel}');
    try {
      final srcLen = e.file.lengthSync();
      final dstLen = target.lengthSync();
      if (srcLen != dstLen) {
        bad++;
        continue;
      }
      if (srcLen > 0) {
        final a = e.file.openSync();
        final b = target.openSync();
        try {
          final headLen = srcLen < 4096 ? srcLen : 4096;
          a.setPositionSync(0);
          b.setPositionSync(0);
          if (!_bytesEqual(a.readSync(headLen), b.readSync(headLen))) {
            bad++;
            continue;
          }
          if (srcLen > 4096) {
            final off = srcLen - 4096;
            a.setPositionSync(off);
            b.setPositionSync(off);
            if (!_bytesEqual(a.readSync(4096), b.readSync(4096))) {
              bad++;
              continue;
            }
          }
        } finally {
          a.closeSync();
          b.closeSync();
        }
      }
      files++;
      bytes += dstLen;
    } catch (_) {
      bad++;
    }
  }
  return (
    ok: bad == 0 && files == entries.length,
    files: files,
    bytes: bytes,
    bad: bad,
    us: sw.elapsedMicroseconds,
  );
}

bool _bytesEqual(Uint8List a, Uint8List b) {
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

void _emit(Map<String, Object?> json) {
  final line = 'BENCH097 ${jsonEncode(json)}';
  // ignore: avoid_print
  print(line);
  try {
    File(kResultPath).writeAsStringSync(
      '$line\n',
      mode: FileMode.append,
      flush: true,
    );
  } catch (_) {
    // 写不进文件也要留在 logcat 里。
  }
}
