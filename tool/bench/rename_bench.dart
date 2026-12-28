/// P11 真机微基准：`Directory.rename` 的成本是否随目录内文件数增长。
///
/// **不是测试、不进生产**：只作为 `flutter build apk --profile -t` 的临时入口。
/// 在真机 `/storage/emulated/0/1/pica/test/p11_rename_bench/` 下创建
/// 60 × 200 KiB 的目录与空目录，分别计时同父目录 rename。
///
/// 构建/运行（只允许 profile）：
/// ```text
/// flutter build apk --profile --target-platform android-arm64 `
///   -t tool/bench/rename_bench.dart
/// adb -s 192.168.5.14:5555 install -r build/app/outputs/flutter-apk/app-profile.apk
/// adb -s 192.168.5.14:5555 shell am start -n shiki.picakeep/.MainActivity
/// ```
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';

const String kRoot =
    '/storage/emulated/0/1/pica/test/p11_rename_bench';
const String kOut = '/storage/emulated/0/1/pica/test/p11_rename_bench.jsonl';
const int kFiles = 60;
const int kFileBytes = 200 * 1024;
const int kRounds = 5;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final started = DateTime.now();
  try {
    final root = Directory(kRoot);
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
    await root.create(recursive: true);
    _emit(<String, Object?>{
      'event': 'inventory',
      'root': kRoot,
      'files': kFiles,
      'file_bytes': kFileBytes,
      'rounds': kRounds,
      'started': started.toIso8601String(),
    });

    for (var round = 1; round <= kRounds; round++) {
      // 1) 生产形态：刚写完 60 个文件、未 sync，立刻目录 rename。
      final src = Directory('$kRoot/with_files_$round');
      await src.create(recursive: true);
      await _writeFiles(src);
      final unsynced = await _timeRename(src.path, '${src.path}_renamed');

      // 2) 同一份内容 sync 后再 rename：隔离"rename 本身"与"脏页回写"。
      final syncedSrc = Directory('$kRoot/with_files_synced_$round');
      await syncedSrc.create(recursive: true);
      await _writeFiles(syncedSrc);
      await _sync();
      final synced = await _timeRename(
          syncedSrc.path, '${syncedSrc.path}_renamed');

      // 3) 空目录 rename，作为同文件系统同父目录的基线。
      final empty = Directory('$kRoot/empty_$round');
      await empty.create(recursive: true);
      final emptyResult =
          await _timeRename(empty.path, '${empty.path}_renamed');

      _emit(<String, Object?>{
        'event': 'run',
        'round': round,
        'with_files_unsynced_us': unsynced,
        'with_files_synced_us': synced,
        'empty_dir_us': emptyResult,
        'with_files_unsynced_ms': _ms(unsynced),
        'with_files_synced_ms': _ms(synced),
        'empty_dir_ms': _ms(emptyResult),
        'at': DateTime.now().toIso8601String(),
      });

      for (final path in <String>[
        '${src.path}_renamed',
        '${syncedSrc.path}_renamed',
        '${empty.path}_renamed',
      ]) {
        final dir = Directory(path);
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      }
      await _sync();
    }

    _emit(<String, Object?>{'event': 'done'});
  } catch (e, st) {
    _emit(<String, Object?>{'event': 'fatal', 'error': '$e', 'stack': '$st'});
  }
  await Future<void>.delayed(const Duration(milliseconds: 300));
  exit(0);
}

Future<void> _writeFiles(Directory dir) async {
  final payload = List<int>.filled(kFileBytes, 0x5a);
  for (var i = 0; i < kFiles; i++) {
    await File('${dir.path}/${i.toString().padLeft(3, '0')}.bin')
        .writeAsBytes(payload, flush: false);
  }
}

Future<int> _timeRename(String from, String to) async {
  final watch = Stopwatch()..start();
  await Directory(from).rename(to);
  watch.stop();
  return watch.elapsedMicroseconds;
}

double _ms(int us) => double.parse((us / 1000).toStringAsFixed(1));

Future<void> _sync() async {
  try {
    await Process.run('/system/bin/sync', const <String>[]);
  } catch (_) {
    // sync 失败不把这一轮判死；下一轮仍可对照。
  }
}

void _emit(Map<String, Object?> json) {
  final line = 'BENCH_P11_RENAME ${jsonEncode(json)}';
  // ignore: avoid_print
  print(line);
  try {
    File(kOut).writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
  } catch (_) {}
}
