import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_snapshot_copy_worker.dart';

void main() {
  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_pixiv_copy_worker_');
  });

  tearDown(() async {
    await workspace.delete(recursive: true);
  });

  test('4-worker 多文件复制保留快照，字节和文件计数单调到终值', () async {
    final source = Directory(p.join(workspace.path, 'source'));
    final target = p.join(workspace.path, 'target');
    await source.create();
    for (var i = 0; i < 12; i++) {
      final bytes = List<int>.generate(
        32 * 1024 + i * 997,
        (index) => (index + i) & 0xff,
        growable: false,
      );
      final file = File(p.join(source.path, 'group_${i % 3}', '$i.bin'));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
    }
    final snapshot = await PixivLibrary.snapshotOf(source.path);
    final processed = <int>[];
    final completed = <int>[];
    final totals = <int>[];
    final fileTotals = <int>[];

    final written = await copyPixivSnapshotInBackground(
      source.path,
      target,
      Map<String, dynamic>.from(snapshot),
      workerCount: 4,
      onProgress: (bytes, totalBytes, file, current, currentTotal,
          completedFiles, totalFiles) {
        processed.add(bytes);
        totals.add(totalBytes);
        completed.add(completedFiles);
        fileTotals.add(totalFiles);
      },
    );

    expect(
        PixivLibrary.snapshotMatches(
          Map<String, dynamic>.from(snapshot),
          written,
        ),
        isTrue);
    expect(processed, isNotEmpty);
    expect(completed, isNotEmpty);
    expect(processed, orderedEquals(processed.toList()..sort()));
    expect(completed, orderedEquals(completed.toList()..sort()));
    expect(processed.last, totals.last);
    expect(completed.last, fileTotals.last);
    expect(fileTotals.last, 12);
    expect((written['files'] as Map).length, 12);
  });

  test('size-only 快照复制不生成 sha256 字段', () async {
    final source = Directory(p.join(workspace.path, 'source_size_only'));
    final target = p.join(workspace.path, 'target_size_only');
    await source.create();
    await File(p.join(source.path, 'page.bin')).writeAsBytes(
      List<int>.generate(4096, (index) => index & 0xff),
      flush: true,
    );

    final snapshot = await PixivLibrary.snapshotOf(
      source.path,
      includeDigest: false,
    );
    final sourceFile = (snapshot['files'] as Map)['page.bin'] as Map;
    expect(sourceFile.containsKey('sha256'), isFalse);

    final written = await copyPixivSnapshotInBackground(
      source.path,
      target,
      Map<String, dynamic>.from(snapshot),
    );
    final targetFile = (written['files'] as Map)['page.bin'] as Map;
    expect(targetFile.containsKey('sha256'), isFalse);
    expect(PixivLibrary.snapshotMatches(snapshot, written), isTrue);
  });
}
