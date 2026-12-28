import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/migration_background_io.dart';

typedef _EntrySnapshot = ({
  bool worker,
  int bytes,
  Map<String, int> sizes,
  Set<String> directories,
});
typedef _PlanSnapshot = ({
  bool worker,
  bool known,
  int bytes,
  List<String> entries,
  int scannedEntries,
});

Future<_EntrySnapshot> _readEntry(String path, {bool file = false}) async {
  final directories = <String>{};
  final scan = await scanEntryForCopy(
    file ? File(path) : Directory(path),
    // Force the existing asynchronous traversal when this runs on the caller.
    // Inside runMigrationIo the worker's synchronous branch still takes priority.
    abort: () => false,
    dirsOut: directories,
  );
  return (
    worker: isMigrationIoWorker,
    bytes: scan.bytes,
    sizes: scan.sizes,
    directories: directories,
  );
}

Future<_EntrySnapshot> _workerEntry(String path, {bool file = false}) =>
    runMigrationIo(() => _readEntry(path, file: file));

Future<_PlanSnapshot> _workerPlan(
  String source,
  String target, {
  Duration budget = const Duration(seconds: 8),
}) =>
    runMigrationIo(() async {
      debugDownloadMigrationScanBudget = budget;
      debugMigrationScanStatCalls = 0;
      final plan = await scanDownloadMigrationSource(from: source, to: target);
      if (plan == null) {
        throw StateError('The readable source must yield a plan');
      }
      return (
        worker: isMigrationIoWorker,
        known: plan.totalBytesKnown,
        bytes: plan.totalBytes,
        entries:
            plan.orderedEntries.map((entry) => p.basename(entry.path)).toList(),
        scannedEntries: debugMigrationScanStatCalls,
      );
    });

// IOOverrides intentionally makes runMigrationIo stay local. The explicit
// isolate is therefore essential in the caller-IO regression below; the test
// must not accidentally validate the local fallback instead of a real worker.
Future<_PlanSnapshot> _freshIsolatePlan(String source, String target) =>
    Isolate.run(() => _workerPlan(source, target));

final class _RejectCallerStats extends IOOverrides {
  var attempts = 0;

  @override
  FileStat statSync(String path) {
    attempts++;
    throw StateError('Synchronous metadata read on the caller: $path');
  }
}

Future<({bool worker, bool completed, int checks})> _abortInsideWorker(
  String path,
) =>
    runMigrationIo(() async {
      var checks = 0;
      try {
        await scanEntryForCopy(
          Directory(path),
          abort: () => ++checks >= 5,
        );
        return (worker: isMigrationIoWorker, completed: true, checks: checks);
      } catch (_) {
        return (worker: isMigrationIoWorker, completed: false, checks: checks);
      }
    });

void main() {
  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_prescan_worker_');
  });

  tearDown(() async => workspace.delete(recursive: true));

  Future<void> write(String root, String relative, int size) async {
    final file = File(p.join(root, relative));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List<int>.filled(size, 0x31));
  }

  test('real worker preserves the async traversal sizes and empty directories',
      () async {
    final root = p.join(workspace.path, 'comic');
    await write(root, 'cover.jpg', 5);
    await write(root, p.join('chapter', 'page.bin'), 17);
    await write(root, p.join('chapter', 'deep', '零字节.bin'), 0);
    await Directory(p.join(root, 'empty', 'nested')).create(recursive: true);

    final local = await _readEntry(root);
    final worker = await _workerEntry(root);
    expect(local.worker, isFalse);
    expect(worker.worker, isTrue,
        reason: 'The synchronous worker branch must run');
    expect(worker.bytes, 22);
    expect(worker.sizes, {
      'cover.jpg': 5,
      p.join('chapter', 'page.bin'): 17,
      p.join('chapter', 'deep', '零字节.bin'): 0,
    });
    expect(worker.directories, {
      'chapter',
      p.join('chapter', 'deep'),
      'empty',
      p.join('empty', 'nested'),
    });
    expect(worker.bytes, local.bytes);
    expect(worker.sizes, local.sizes);
    expect(worker.directories, local.directories);
  });

  test('real worker keeps the single-file key and zero-byte file size',
      () async {
    await write(workspace.path, 'one.bin', 11);
    await write(workspace.path, 'zero.bin', 0);

    final one =
        await _workerEntry(p.join(workspace.path, 'one.bin'), file: true);
    final zero =
        await _workerEntry(p.join(workspace.path, 'zero.bin'), file: true);
    expect(one.worker, isTrue);
    expect(one.bytes, 11);
    expect(one.sizes, {'': 11});
    expect(one.directories, isEmpty);
    expect(zero.worker, isTrue);
    expect(zero.bytes, 0);
    expect(zero.sizes, {'': 0});
  });

  test('worker plan totals content, retains empty entries and filters target',
      () async {
    final source = p.join(workspace.path, 'source');
    final target = p.join(source, 'destination', 'download');
    await write(source, p.join('large', 'a.bin'), 23);
    await write(source, 'small.bin', 3);
    await Directory(p.join(source, 'empty')).create();
    await write(source, 'download.db', 100);
    await write(source, 'download.db.bak-123', 101);
    await write(source, '.nomedia', 102);
    await write(target, 'must-not-be-counted.bin', 103);

    final plan = await _workerPlan(source, target);
    expect(plan.worker, isTrue);
    expect(plan.known, isTrue);
    expect(plan.bytes, 26);
    expect(plan.entries, ['large', 'small.bin', 'empty']);
    expect(plan.scannedEntries, 3);
    expect(await File(p.join(target, 'must-not-be-counted.bin')).length(), 103);
  });

  test('actual isolate prescan never stats on the guarded caller', () async {
    final source = p.join(workspace.path, 'source');
    final target = p.join(workspace.path, 'target');
    await write(source, p.join('comic', 'page.bin'), 31);
    final guard = _RejectCallerStats();

    final plan = await IOOverrides.runWithIOOverrides(
      () => _freshIsolatePlan(source, target),
      guard,
    );
    expect(plan.worker, isTrue);
    expect(plan.known, isTrue);
    expect(plan.bytes, 31);
    expect(guard.attempts, 0);
    expect(await Directory(target).exists(), isFalse,
        reason: 'Readonly prescan must not create the destination');
    expect(await File(p.join(source, 'comic', 'page.bin')).length(), 31);
  });

  test('worker rejects a nested link and marks its plan size unknown',
      () async {
    final source = p.join(workspace.path, 'source');
    final comic = p.join(source, 'comic');
    final real = p.join(comic, 'page.bin');
    final linked = p.join(comic, 'link.bin');
    final target = p.join(workspace.path, 'target');
    await write(comic, 'page.bin', 13);
    try {
      await Link(linked).create(real);
    } on FileSystemException catch (error) {
      markTestSkipped('The environment cannot create a symbolic link: $error');
      return;
    }

    await expectLater(
      _workerEntry(comic),
      throwsA(isA<FileSystemException>()
          .having((error) => error.message, 'message', '目录内含链接，不能迁移')
          .having((error) => error.path, 'path', linked)),
    );
    final plan = await _workerPlan(source, target);
    expect(plan.worker, isTrue);
    expect(plan.known, isFalse);
    expect(plan.bytes, 0);
    expect(plan.entries, ['comic']);
    expect(await File(real).length(), 13);
    expect(await Link(linked).exists(), isTrue);
    expect(await Directory(target).exists(), isFalse);
  });

  test('zero worker budget keeps the entry list but never claims known bytes',
      () async {
    final source = p.join(workspace.path, 'source');
    final target = p.join(workspace.path, 'target');
    await write(source, p.join('comic', 'page.bin'), 19);
    await write(source, 'other.bin', 7);

    final plan = await _workerPlan(source, target, budget: Duration.zero);
    expect(plan.worker, isTrue);
    expect(plan.known, isFalse);
    expect(plan.bytes, 0);
    expect(plan.entries.toSet(), {'comic', 'other.bin'});
    expect(plan.scannedEntries, 0);
    expect(await Directory(target).exists(), isFalse);
    expect(await File(p.join(source, 'comic', 'page.bin')).length(), 19);
    expect(await File(p.join(source, 'other.bin')).length(), 7);
  });

  test('worker checks the abort budget inside a single large directory',
      () async {
    final source = p.join(workspace.path, 'source');
    for (var i = 0; i < 32; i++) {
      await write(source, 'page-$i.bin', i);
    }

    final result = await _abortInsideWorker(source);
    expect(result.worker, isTrue);
    expect(result.completed, isFalse,
        reason: 'A giant entry must stop before finishing its file loop');
    expect(result.checks, 5);
    final files = await Directory(source).list().toList();
    expect(files, hasLength(32));
    expect(await File(p.join(source, 'page-31.bin')).length(), 31);
  });
}
