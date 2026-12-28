/// 台架：单独量「新建目标文件」这一次 `open()` 的成本，按文件名扩展名分组。
///
/// 背景：真机台架测到 `openOut` 平均 **40.3 ms/次**（5773 次共 232.5 s，
/// 占全部 IO 的 74%）。同一台机上 TwinTrack 却快一倍。两者打开方式逐字相同
/// （`File(path).open(mode: FileMode.write)`），所以怀疑点在**文件名**上：
/// 带媒体扩展名的新文件在 `/storage/emulated`（FUSE）上可能触发 MediaProvider
/// 的插入，而 `.downloading` / `.part` 这类不会被接管。
///
/// 本台架只做一件事：在同一个目录里，按不同命名各建 N 个固定大小文件，
/// 只对 `open()` 计时，其余（write/close）也记但不作判据。
///
/// 构建：
/// ```
/// flutter build apk --profile --target-platform android-arm64 --no-pub ^
///   --target=tool/probe_ext.dart
/// ```
/// 输出：`/sdcard/1/pica/zprobe/ext_out.txt`
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;

const String _root = '/sdcard/1/pica/zprobe/ext';
const String _out = '/sdcard/1/pica/zprobe/ext_out.txt';
const int _n = 100;
const int _bytes = 64 * 1024;

Future<void> _emit(String line) async {
  // ignore: avoid_print
  print(line);
  await File(_out).writeAsString('$line\n', mode: FileMode.append, flush: true);
}

String _stats(List<int> us) {
  if (us.isEmpty) return 'n=0';
  final sorted = List<int>.from(us)..sort();
  int at(double q) => sorted[((sorted.length - 1) * q).round()];
  return 'avg=${(us.reduce((a, b) => a + b) / us.length / 1000).toStringAsFixed(2)}ms'
      ' p50=${(at(0.5) / 1000).toStringAsFixed(2)}ms'
      ' p90=${(at(0.9) / 1000).toStringAsFixed(2)}ms'
      ' max=${(sorted.last / 1000).toStringAsFixed(2)}ms';
}

/// 在 [dir] 里按 [nameFor] 建 [count] 个文件，返回 open/write/close 的微秒样本。
Future<Map<String, List<int>>> _runGroup(
  Directory dir,
  String Function(int i) nameFor, {
  int count = _n,
  List<String>? reusePaths,
}) async {
  final buffer = Uint8List(_bytes);
  final openUs = <int>[];
  final writeUs = <int>[];
  final closeUs = <int>[];
  for (var i = 0; i < count; i++) {
    final path = reusePaths != null ? reusePaths[i] : p.join(dir.path, nameFor(i));
    final sw = Stopwatch()..start();
    final handle = await File(path).open(mode: FileMode.write);
    openUs.add(sw.elapsedMicroseconds);
    sw.reset();
    await handle.writeFrom(buffer, 0, _bytes);
    writeUs.add(sw.elapsedMicroseconds);
    sw.reset();
    await handle.close();
    closeUs.add(sw.elapsedMicroseconds);
  }
  return <String, List<int>>{
    'open': openUs,
    'write': writeUs,
    'close': closeUs,
  };
}

Future<void> _report(String tag, Map<String, List<int>> r) async {
  await _emit('EXT|$tag'
      '|open:${_stats(r['open']!)}'
      '|write:${_stats(r['write']!)}'
      '|close:${_stats(r['close']!)}');
}

Future<void> _wipe(String path) async {
  final d = Directory(path);
  if (await d.exists()) await d.delete(recursive: true);
  await d.create(recursive: true);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await _wipe(_root);
  await File(_out).writeAsString('EXT|start|n=$_n|bytes=$_bytes|root=$_root\n');

  final dir = Directory(_root);
  final common = Directory(p.join(_root, 'common'))..createSync(recursive: true);

  final aNames = <String>[for (var i = 0; i < _n; i++) p.join(common.path, 'probe_${i.toString().padLeft(3, '0')}.bin')];
  final bNames = <String>[for (var i = 0; i < _n; i++) p.join(common.path, 'probe_${i.toString().padLeft(3, '0')}.jpg')];
  final cNames = <String>[for (var i = 0; i < _n; i++) p.join(common.path, 'probe_${i.toString().padLeft(3, '0')}.downloading')];
  final dNames = <String>[for (var i = 0; i < _n; i++) p.join(common.path, 'probe_${i.toString().padLeft(3, '0')}.jpg.part')];

  // 第一遍：A(.bin) B(.jpg) C(.downloading) D(.jpg.part)
  await _report('r1|A|new|.bin', await _runGroup(common, (i) => 'probe_${i.toString().padLeft(3, '0')}.bin'));
  await _report('r1|B|new|.jpg', await _runGroup(common, (i) => 'probe_${i.toString().padLeft(3, '0')}.jpg'));
  await _report('r1|C|new|.downloading', await _runGroup(common, (i) => 'probe_${i.toString().padLeft(3, '0')}.downloading'));
  await _report('r1|D|new|.jpg.part', await _runGroup(common, (i) => 'probe_${i.toString().padLeft(3, '0')}.jpg.part'));

  // E：重新打开 A 里**已存在**的文件（O_TRUNC 而非新建 inode）
  await _report('r1|E|exists|.bin', await _runGroup(common, (i) => '', reusePaths: aNames));

  // F：在全新空子目录里建 .jpg
  final fresh = Directory(p.join(_root, 'fresh_sub'))..createSync(recursive: true);
  await _report('r1|F|new|.jpg|emptyDir', await _runGroup(fresh, (i) => 'probe_${i.toString().padLeft(3, '0')}.jpg'));

  // G：在已有 2000 个条目的目录里建 .jpg
  final many = Directory(p.join(_root, 'many'))..createSync(recursive: true);
  final filler = Uint8List(1);
  for (var i = 0; i < 2000; i++) {
    final f = File(p.join(many.path, 'filler_${i.toString().padLeft(4, '0')}.txt'));
    final h = await f.open(mode: FileMode.write);
    await h.writeFrom(filler, 0, 1);
    await h.close();
  }
  await _report('r1|G|new|.jpg|2000entries', await _runGroup(many, (i) => 'probe_${i.toString().padLeft(3, '0')}.jpg'));

  // 第二遍：倒序复测 A/B/C/D，控制漂移（同名会命中「已存在」分支，所以换前缀）
  await _report('r2|B2|new|.jpg', await _runGroup(common, (i) => 'r2_${i.toString().padLeft(3, '0')}.jpg'));
  await _report('r2|A2|new|.bin', await _runGroup(common, (i) => 'r2_${i.toString().padLeft(3, '0')}.bin'));
  await _report('r2|C2|new|.downloading', await _runGroup(common, (i) => 'r2_${i.toString().padLeft(3, '0')}.downloading'));

  // 清掉所有试验文件，不留垃圾
  await _wipe(_root);
  await dir.delete(recursive: true);
  await _emit('EXT|done');
  exit(0);
}
