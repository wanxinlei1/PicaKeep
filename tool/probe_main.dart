/// 台架入口：在真机上空跑一次（或多次）文件级快路径复制，用来量「有效并发 p」。
///
/// **为什么需要它**：正式测量要通过设置页的「本应用下载目录 → 转移已下载的数据」
/// 触发，那条路要求屏幕亮着、应用在前台（进度视图在树上），本机当时锁屏 +
/// 接近传感器遮挡，无法驱动。这个入口直接调 [runFastCopy]——**同一个函数、
/// 同一份 FUSE 目标、同样 4 个 worker**——只是不挂进度视图，因此它回答的是
/// 「IO 层到底有没有真正并发」，不回答「UI 链吃掉多少」。
///
/// 构建：
/// ```
/// flutter build apk --profile --target-platform android-arm64 --no-pub ^
///   --target=tool/probe_main.dart --dart-define=PICA_FAST_PROBE=1
/// ```
/// 输出写 `/sdcard/1/pica/zprobe/harness_out.txt`，同时 print 到 logcat（tag flutter）。
library;

import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:picakeep/foundation/migration_fast_copy.dart';

const String _src = '/sdcard/1/pica/zprobe/src';
const String _dst = '/sdcard/1/pica/zprobe/harness_dst';
const String _out = '/sdcard/1/pica/zprobe/harness_out.txt';
const int _rounds = 2;

/// `PICA_HARNESS_REUSE=1`：第 2 轮**不清**目标目录，直接覆盖已存在的同名文件。
///
/// 用来把「新建 inode」与「打开已存在」在全量规模上分开：
/// 扩展名台架已测出单次 `open` 新建 6.2 ms / 已存在 1.6 ms（3.9×），
/// 这里验证这个差值在 4 并发 + 5773 文件下到底值多少墙钟。
/// 若第 2 轮从 ~80 s 掉到 ~40 s，则「目标是不是热的」就足以解释跨项目 2× 差距。
const bool _reuseTarget = String.fromEnvironment('PICA_HARNESS_REUSE') == '1';

String _ms(int us) => '${us ~/ 1000}ms';

Future<void> _emit(String line) async {
  // 两路都写：logcat 可能被限流，文件更可靠。
  // ignore: avoid_print
  print(line);
  await File(_out).writeAsString('$line\n', mode: FileMode.append, flush: true);
}

Future<void> _wipe(String path) async {
  final dir = Directory(path);
  if (await dir.exists()) {
    await dir.delete(recursive: true);
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await _wipe(_out);

  final meta = 'HARNESS|workers=${effectiveFastCopyWorkers()}'
      '|chunk=${effectiveFastCopyWriteChunkBytes()}'
      '|probe=$kFastProbeEnabled|src=$_src|dst=$_dst|rounds=$_rounds';
  await _emit(meta);

  for (var round = 1; round <= _rounds; round++) {
    final reuseThisRound = _reuseTarget && round > 1;
    if (!reuseThisRound) {
      await _wipe(_dst);
    }
    debugResetFastCopyProbe();
    final watch = Stopwatch()..start();
    final result = await runFastCopy(
      sourceRoot: _src,
      targetRoot: _dst,
      // 生产路径传的是构建进度对象的回调；这里只给一个空回调，让 50 ms
      // 时间片照常走（onBytes/report 两栏依然有意义），但不构造对象。
      onProgress: (FastCopyProgress progress) {},
      knownTree: null,
      workerCount: 0,
      writeChunkBytes: 0,
      progressIntervalMs: kFastCopyProgressIntervalMs,
    );
    watch.stop();

    final p = fastCopyProbe;
    final ioUs =
        p.openInUs + p.openUs + p.readUs + p.writeUs + p.fstatUs + p.closeUs;
    final dartUs = p.onBytesUs + p.reportUs;
    final pIo = p.workerUs > 0 ? (ioUs / p.workerUs) : 0.0;
    await _emit(
      'PROBE|round=$round'
      '|reuseTarget=$reuseThisRound'
      '|files=${result.files}/${result.totalFiles}'
      '|bytes=${result.bytes}'
      '|failures=${result.failures.length}'
      '|outerWall=${watch.elapsedMilliseconds}ms'
      '|wall=${_ms(p.wallUs)}'
      '|workers=${_ms(p.workerUs)}'
      '|scan=${_ms(p.scanUs)}'
      '|mkdir=${_ms(p.mkdirUs)}'
      '|openIn=${_ms(p.openInUs)}/${p.openInCalls}'
      '|openOut=${_ms(p.openUs)}/${p.openCalls}'
      '|read=${_ms(p.readUs)}/${p.readCalls}'
      '|write=${_ms(p.writeUs)}/${p.writeCalls}'
      '|fstat=${_ms(p.fstatUs)}/${p.fstatCalls}'
      '|close=${_ms(p.closeUs)}/${p.closeCalls}'
      '|onBytes=${_ms(p.onBytesUs)}/${p.onBytesCalls}'
      '|report=${_ms(p.reportUs)}/${p.reportCalls}'
      '|ioUs=$ioUs|dartUs=$dartUs'
      '|p_io=${pIo.toStringAsFixed(2)}',
    );
  }

  await _emit('HARNESS|done');
  exit(0);
}
