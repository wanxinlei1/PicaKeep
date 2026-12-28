import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/file_copy_progress.dart';

/// 101 复查：全局单例 buffer 在 4 并发下是否会被交叉覆盖。
///
/// 场景：4 个 `copyFileWithProgress` 同时跑，每个文件内容不同。
/// 若 buffer 被两个 worker 交叉使用，目标文件内容会串（长度仍对）。
void main() {
  test('4 并发复制：复用 buffer 是否导致内容串写', () async {
    final src = await Directory.systemTemp.createTemp('tt_conc_src_');
    final dst = await Directory.systemTemp.createTemp('tt_conc_dst_');
    try {
      debugResetCopyBufferPool();
      debugCopyChunkBytesOverride = 64 * 1024;

      const files = 4;
      const size = 300 * 1024;
      final expected = <String, List<int>>{};
      for (var i = 0; i < files; i++) {
        final bytes = List<int>.generate(size, (j) => ((i + 1) * 37 + j) % 251);
        final f = File('${src.path}/f$i.bin');
        await f.writeAsBytes(bytes);
        expected['$i'] = bytes;
      }

      final results = await Future.wait([
        for (var i = 0; i < files; i++)
          copyFileWithProgress(
            File('${src.path}/f$i.bin'),
            '${dst.path}/o$i.bin',
            onBytes: (_, __) {},
          ),
      ]);

      for (var i = 0; i < files; i++) {
        expect(results[i], size);
        final actual = await File('${dst.path}/o$i.bin').readAsBytes();
        expect(actual, expected['$i'],
            reason: '文件 $i 内容必须与源一致（串写会在这里失败）');
      }
      // ignore: avoid_print
      print('ALLOC_COUNT=$debugCopyBufferAllocCount');
    } finally {
      await src.delete(recursive: true);
      await dst.delete(recursive: true);
      debugCopyChunkBytesOverride = 0;
    }
  });
}
