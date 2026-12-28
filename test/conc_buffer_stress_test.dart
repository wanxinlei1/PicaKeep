import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/file_copy_progress.dart';

/// 101 复查（压力版）：全局单例 buffer 在 8 并发、多轮、较大文件下是否串写。
void main() {
  test('8 并发 × 40 文件 × 800KiB：复用 buffer 压力测试', () async {
    final src = await Directory.systemTemp.createTemp('tt_conc2_src_');
    final dst = await Directory.systemTemp.createTemp('tt_conc2_dst_');
    try {
      debugResetCopyBufferPool();
      debugCopyChunkBytesOverride = 512 * 1024;

      const files = 40;
      const size = 800 * 1024;
      final expected = <int, List<int>>{};
      for (var i = 0; i < files; i++) {
        final bytes = List<int>.generate(size, (j) => ((i + 1) * 53 + j * 7) % 251);
        await File('${src.path}/f$i.bin').writeAsBytes(bytes);
        expected[i] = bytes;
      }

      var corrupted = 0;
      for (var round = 0; round < 5; round++) {
        final futures = <Future<int>>[];
        for (var i = 0; i < files; i++) {
          futures.add(copyFileWithProgress(
            File('${src.path}/f$i.bin'),
            '${dst.path}/r${round}_o$i.bin',
            onBytes: (_, __) {},
          ));
        }
        await Future.wait(futures);

        for (var i = 0; i < files; i++) {
          final actual = await File('${dst.path}/r${round}_o$i.bin').readAsBytes();
          if (!_same(actual, expected[i]!)) {
            corrupted++;
            // ignore: avoid_print
            print('CORRUPT round=$round file=$i firstDiff=${_firstDiff(actual, expected[i]!)}');
          }
        }
      }
      // ignore: avoid_print
      print('STRESS corrupted=$corrupted alloc=$debugCopyBufferAllocCount');
      expect(corrupted, 0, reason: '复用 buffer 在 8 并发下不得串写');
    } finally {
      await src.delete(recursive: true);
      await dst.delete(recursive: true);
      debugCopyChunkBytesOverride = 0;
      debugResetCopyBufferPool();
    }
  });
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

int _firstDiff(List<int> a, List<int> b) {
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    if (a[i] != b[i]) return i;
  }
  return n;
}
