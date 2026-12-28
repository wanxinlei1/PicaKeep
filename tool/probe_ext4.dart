/// 台架：**4 路并发**下，按目标文件名扩展名分组，量新建文件 `open()` 的成本。
///
/// 为什么单要这一版：`tool/probe_ext.dart` 是**单线程顺序**跑的，测出
/// `.jpg`(6.19) ≈ `.downloading`(6.63) ≈ `.bin`(11.36)，得出「扩展名无差别」。
/// 但真机上「新建一个文件」在 **4 路并发**时从 2.02 ms 涨到 25.9–40.3 ms，
/// 说明加价只在并发下出现。若那个加价与**扩展名/命名**有关（例如
/// 媒体扩展名会触发 MediaProvider 争用），单线程实验根本看不见。
///
/// 本台架让 4 个命名方案**同时**各建 N 个文件，互相当作对方的并发背景。
///
/// 构建：
/// ```
/// flutter build apk --profile --target-platform android-arm64 --no-pub ^
///   --target=tool/probe_ext4.dart
/// ```
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;

const String _root = '/sdcard/1/pica/zprobe/ext4';
const String _out = '/sdcard/1/pica/zprobe/ext4_out.txt';
const int _perGroup = 200;
const int _bytes = 64 * 1024;

Future<void> _emit(String line) async {
  // ignore: avoid_print
  print(line);
  await File(_out).writeAsString('$line\n', mode: FileMode.append, flush: true);
}

Future<void> _wipe(String path) async {
  final d = Directory(path);
  if (await d.exists()) await d.delete(recursive: true);
  await d.create(recursive: true);
}

Future<List<int>> _build(Directory dir, String ext, int wave) async {
  final buffer = Uint8List(_bytes);
  final openUs = <int>[];
  for (var i = 0; i < _perGroup; i++) {
    final name = 'w${wave}_${i.toString().padLeft(4, '0')}$ext';
    final path = p.join(dir.path, name);
    final sw = Stopwatch()..start();
    final handle = await File(path).open(mode: FileMode.write);
    openUs.add(sw.elapsedMicroseconds);
    await handle.writeFrom(buffer, 0, _bytes);
    await handle.close();
  }
  return openUs;
}

String _stats(List<int> us) {
  final s = List<int>.from(us)..sort();
  int at(double q) => s[((s.length - 1) * q).round()];
  return 'avg=${(us.reduce((a, b) => a + b) / us.length / 1000).toStringAsFixed(2)}ms'
      ' p50=${(at(0.5) / 1000).toStringAsFixed(2)}ms'
      ' p90=${(at(0.9) / 1000).toStringAsFixed(2)}ms';
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await _wipe(_root);
  await File(_out).writeAsString(
      'EXT4|start|perGroup=$_perGroup|bytes=$_bytes|workers=4\n');

  final dir = Directory(_root);
  const exts = <String>['.jpg', '.downloading', '.bin', '.jpg.part'];

  for (var wave = 1; wave <= 2; wave++) {
    // 4 个命名方案同时开跑 —— 每个 task 就是一个「worker」。
    final results = await Future.wait(<Future<List<int>>>[
      for (final ext in exts) _build(dir, ext, wave),
    ]);
    for (var i = 0; i < exts.length; i++) {
      await _emit('EXT4|wave=$wave|ext=${exts[i]}|${_stats(results[i])}');
    }
  }

  // 收尾：只删本台架自己造的目录
  await dir.delete(recursive: true);
  await _emit('EXT4|done');
  exit(0);
}
