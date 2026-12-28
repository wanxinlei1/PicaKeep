import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/file_copy_progress.dart';
import 'package:picakeep/foundation/migration_fast_copy.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_fastcopy_cleanup_');
    debugFastCopyEnabled = true;
    debugFastCopyFileFails = null;
    debugMigrationAfterCopyPublish = null;
    debugResetRenameDiagnostics();
    debugCopyFsyncOverride = -1;
    debugCopySyncProbe = null;
  });

  tearDown(() async {
    debugFastCopyEnabled = true;
    debugFastCopyFileFails = null;
    debugMigrationAfterCopyPublish = null;
    debugCopyFsyncOverride = -1;
    debugCopySyncProbe = null;
    await workspace.delete(recursive: true);
  });

  Future<({String source, String target})> seed() async {
    final source = p.join(workspace.path, 'source');
    final target = p.join(workspace.path, 'target');
    final page = File(p.join(source, 'comic', 'page.bin'));
    await page.parent.create(recursive: true);
    await page.writeAsBytes(<int>[1, 2, 3], flush: true);
    await Directory(target).create(recursive: true);
    return (source: source, target: target);
  }

  bool copiedAll(DownloadMigrationProgress progress) =>
      progress.phase == DownloadMigrationPhase.copying &&
      progress.total > 0 &&
      progress.completed == progress.total;

  test('独立快路径不因旧内核fsync开关跳过删源前写回', () async {
    final roots = await seed();
    debugCopyFsyncOverride = 1;
    var syncCalls = 0;
    debugCopySyncProbe = () async {
      syncCalls++;
      expect(await File(p.join(roots.source, 'comic', 'page.bin')).exists(),
          isTrue,
          reason: '写回必须先于删源');
      expect(
          await File(p.join(roots.target, 'comic', 'page.bin')).readAsBytes(),
          <int>[1, 2, 3]);
    };
    final result =
        await migrateDownloadEntries(from: roots.source, to: roots.target);
    expect(result.failures, isEmpty);
    expect(downloadRenameDiagnostics.fastCopyUsed, isTrue);
    expect(syncCalls, 1);
    expect(await Directory(p.join(roots.source, 'comic')).exists(), isFalse);
  });

  test('快路径：复制完成后源新增文件，复核失败并保留新增数据', () async {
    final roots = await seed();
    final latePage = File(p.join(roots.source, 'comic', 'late.bin'));
    var changed = false;

    final result = await migrateDownloadEntries(
      from: roots.source,
      to: roots.target,
      onProgress: (progress) {
        if (!changed && copiedAll(progress)) {
          changed = true;
          latePage.writeAsBytesSync(<int>[4, 5], flush: true);
        }
      },
    );

    expect(changed, isTrue);
    expect(downloadRenameDiagnostics.fastCopyUsed, isTrue);
    expect(result.failures, isNotEmpty);
    expect(result.failedNames, contains('comic'));
    expect(await latePage.readAsBytes(), <int>[4, 5]);
    expect(
        await File(p.join(roots.source, 'comic', 'page.bin')).exists(), isTrue);
  });

  test('快路径：复制完成后目标文件被删除，复核失败并保留源', () async {
    final roots = await seed();
    final sourcePage = File(p.join(roots.source, 'comic', 'page.bin'));
    final targetPage = File(p.join(roots.target, 'comic', 'page.bin'));
    var changed = false;

    final result = await migrateDownloadEntries(
      from: roots.source,
      to: roots.target,
      onProgress: (progress) {
        if (!changed && copiedAll(progress)) {
          changed = true;
          targetPage.deleteSync();
        }
      },
    );

    expect(changed, isTrue);
    expect(downloadRenameDiagnostics.fastCopyUsed, isTrue);
    expect(result.failures, isNotEmpty);
    expect(result.failedNames, contains('comic'));
    expect(await sourcePage.readAsBytes(), <int>[1, 2, 3]);
  });
}
