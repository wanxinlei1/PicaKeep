/// P13 真机台架：把 `runFastCopy` 从 UI 里切出来，在**同一份 1.5 GB
/// 数据集**上跑 worker / write-chunk / 进度时间片矩阵。
///
/// **不是生产入口，不进 lib/**。构建（只允许 profile）：
/// ```text
/// flutter build apk --profile --target-platform android-arm64 `
///   -t tool/bench/fast_copy_bench.dart `
///   --dart-define=PICA_FAST_PROBE=1
/// ```
/// 安装后启动；结果写到 `BENCH_OUT`（默认
/// `/storage/emulated/0/1/pica/test/fast_copy_bench.jsonl`）。
///
/// 每次运行前会**递归删除目标目录**（不计时），然后重新扫描源树。
/// 源目录只读，绝不删除；目标必须在同一卷上。
library;

// 台架就是“测试替身”：需要直接驱动壳的合并周期与通知计数。
// ignore_for_file: invalid_use_of_visible_for_testing_member

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:picakeep/foundation/migration_fast_copy.dart';
import 'package:picakeep/foundation/migration_task.dart';

const String kBenchSrc = String.fromEnvironment(
  'BENCH_SRC',
  defaultValue: '/storage/emulated/0/1/pica/test/测试集',
);
const String kBenchDst = String.fromEnvironment(
  'BENCH_DST',
  defaultValue: '/storage/emulated/0/1/pica/test/bench_target',
);
const String kBenchOut = String.fromEnvironment(
  'BENCH_OUT',
  defaultValue: '/storage/emulated/0/1/pica/test/fast_copy_bench.jsonl',
);
const int kBenchRounds = int.fromEnvironment('BENCH_ROUNDS', defaultValue: 1);
const String kBenchConfigs = String.fromEnvironment(
  'BENCH_CONFIGS',
  defaultValue: 'baseline,4,131072,0,15;'
      'after,4,131072,50,50;'
      'w6,6,131072,50,50;'
      'w8,8,131072,50,50;'
      'c512,4,524288,50,50',
);

class _Config {
  const _Config(
    this.id,
    this.workers,
    this.chunkBytes,
    this.reportIntervalMs,
    this.coalesceMs,
  );

  final String id;
  final int workers;
  final int chunkBytes;
  final int reportIntervalMs;
  final int coalesceMs;
}

List<_Config> _parseConfigs() {
  final result = <_Config>[];
  for (final raw in kBenchConfigs.split(';')) {
    final text = raw.trim();
    if (text.isEmpty) continue;
    final parts = text.split(',');
    if (parts.length != 5) continue;
    final values = <int>[];
    for (var i = 1; i < 5; i++) {
      final v = int.tryParse(parts[i].trim());
      if (v == null) break;
      values.add(v);
    }
    if (values.length != 4) continue;
    result.add(_Config(
      parts[0].trim(),
      values[0],
      values[1],
      values[2],
      values[3],
    ));
  }
  return result;
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: _BenchPage()));
}

class _BenchPage extends StatefulWidget {
  const _BenchPage();

  @override
  State<_BenchPage> createState() => _BenchPageState();
}

class _BenchPageState extends State<_BenchPage> {
  final ValueNotifier<String> _status = ValueNotifier<String>('准备中…');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _runAll());
  }

  @override
  void dispose() {
    _status.dispose();
    super.dispose();
  }

  Future<void> _runAll() async {
    final configs = _parseConfigs();
    final lines = <String>[];
    try {
      await File(kBenchOut).parent.create(recursive: true);
      for (var round = 1; round <= kBenchRounds; round++) {
        // 每轮轮转起点（拉丁方），抵消“总在同一位置”的固定偏差与热漂移。
        final offset = (round - 1) % configs.length;
        final roundConfigs = <_Config>[
          ...configs.skip(offset),
          ...configs.take(offset),
        ];
        for (final config in roundConfigs) {
          _status.value = 'round $round/${kBenchRounds}\n${config.id}\n删除目标…';
          final target = Directory(kBenchDst);
          try {
            if (await target.exists()) {
              await target.delete(recursive: true);
            }
          } catch (e) {
            _status.value = '删除目标失败：$e';
            return;
          }
          // 真实 controller 在复制前会先写 `.nomedia`；没有它，MediaProvider
          // 会边复制边扫描 5,773 张图，把台架数据和线上路径混在一起。
          await Directory(kBenchDst).create(recursive: true);
          await File('$kBenchDst/.nomedia')
              .writeAsBytes(const <int>[], flush: true);
          await Future<void>.delayed(const Duration(seconds: 3));
          _status.value = 'round $round/${kBenchRounds}\n${config.id}\n复制中…';

          MigrationTaskController.debugUiCoalesceMsOverride = config.coalesceMs;
          MigrationTaskController.instance.debugUiNotifyCount = 0;
          MigrationTaskController.instance.resetReportProbe();
          final handle = MigrationTaskController.instance.begin(
            kind: 'fast_copy_bench',
            total: 0,
          );
          final watch = Stopwatch()..start();
          final result = await runFastCopy(
            sourceRoot: kBenchSrc,
            targetRoot: kBenchDst,
            workerCount: config.workers,
            writeChunkBytes: config.chunkBytes,
            progressIntervalMs: config.reportIntervalMs,
            onProgress: (p) {
              // 与 `MigrationTask._onDownloadMigrationChanged` 同口径。
              handle.report(
                stage: 'copying',
                completed: p.doneFiles,
                total: p.totalFiles,
                currentEntry: p.currentRel,
                unit: MigrationUnit.items,
                processedBytes: p.isFileComplete && p.doneFiles < p.totalFiles
                    ? p.doneBytes - p.currentFileBytes
                    : p.doneBytes,
                totalBytes: p.totalBytes,
                currentEntryBytes: p.currentFileBytes,
                currentEntryTotalBytes: p.currentFileTotalBytes,
                overallFraction:
                    p.totalFiles > 0 ? p.doneFiles / p.totalFiles : null,
              );
            },
          );
          watch.stop();
          // 给壳的合并定时器一个刷新窗口；finish 本身会立即 notify。
          await Future<void>.delayed(const Duration(milliseconds: 120));
          handle.finish();
          final notifyCount =
              MigrationTaskController.instance.debugUiNotifyCount;
          final probe = fastCopyProbe;
          final record = <String, Object?>{
            'round': round,
            'id': config.id,
            'workers': config.workers,
            'chunkBytes': config.chunkBytes,
            'reportIntervalMs': config.reportIntervalMs,
            'coalesceMs': config.coalesceMs,
            'copyWallMs': watch.elapsedMilliseconds,
            'files': result.files,
            'bytes': result.bytes,
            'totalFiles': result.totalFiles,
            'isSuccess': result.isSuccess,
            'failures': result.failures.length,
            'notifies': notifyCount,
            'reportCalls': probe.reportCalls,
            'probe': <String, int>{
              'scanUs': probe.scanUs,
              'mkdirUs': probe.mkdirUs,
              'workerUs': probe.workerUs,
              'wallUs': probe.wallUs,
              'openInUs': probe.openInUs,
              'openInCalls': probe.openInCalls,
              'openUs': probe.openUs,
              'openCalls': probe.openCalls,
              'readUs': probe.readUs,
              'readCalls': probe.readCalls,
              'writeUs': probe.writeUs,
              'writeCalls': probe.writeCalls,
              'fstatUs': probe.fstatUs,
              'fstatCalls': probe.fstatCalls,
              'closeUs': probe.closeUs,
              'closeCalls': probe.closeCalls,
              'onBytesUs': probe.onBytesUs,
              'onBytesCalls': probe.onBytesCalls,
              'reportUs': probe.reportUs,
            },
          };
          final line = jsonEncode(record);
          lines.add(line);
          await File(kBenchOut).writeAsString(
            '${lines.join('\n')}\n',
            flush: true,
          );
          _status.value = 'round $round/${kBenchRounds}\n${config.id}\n'
              'copy=${watch.elapsedMilliseconds}ms '
              'report=${probe.reportCalls} notify=$notifyCount';
          await Future<void>.delayed(const Duration(seconds: 2));
        }
      }
      _status.value = '完成\n${lines.length} 条记录\n$kBenchOut';
    } catch (e, s) {
      _status.value = '失败：$e\n$s';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: ValueListenableBuilder<String>(
              valueListenable: _status,
              builder: (_, value, __) => Text(
                value,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 18),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
