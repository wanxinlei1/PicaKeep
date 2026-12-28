import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory workspace;
  late PixivLibrary library;
  setUpAll(() {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
  });
  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk46_library_');
    library = PixivLibrary(p.join(workspace.path, 'library'));
    await library.initialize();
  });
  tearDown(() async {
    await workspace.delete(recursive: true);
  });

  Future<PixivRecord> seed(PixivFolder folder,
      {String id = 'pixiv1',
      String name = '作品_1.png',
      String data = 'original',
      bool directory = false}) async {
    final path = p.join(folder.path, name);
    if (directory) {
      await Directory(path).create();
      await File(p.join(path, '1.png')).writeAsString(data);
    } else {
      await File(path).writeAsString(data);
    }
    final db = PixivLibrary.openDownloads(folder.path);
    try {
      db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
        id,
        '作品',
        '作者',
        1,
        name,
        1.0,
        jsonEncode({'sourceKey': 'pixiv', 'id': id})
      ]);
    } finally {
      db.dispose();
    }
    return library.find(folder.id, id)!;
  }

  test(
      'folder name is the physical name; stable IDs, default and sorting survive reopen',
      () async {
    final a = await library.createFolder('壁纸 🌅');
    final b = await library.createFolder('風景');
    await library.setDefault(a.id);
    await library.reorder([b.id, 'root', a.id]);
    await library.rename(a.id, '壁纸 新');
    final reopened = PixivLibrary(library.root);
    expect(reopened.folders().map((f) => f.id), [b.id, 'root', a.id]);
    expect(reopened.defaultFolder.id, a.id);
    expect(Directory(reopened.folder(a.id).path).existsSync(), isTrue);
    expect(reopened.folder(a.id).libraryId, a.libraryId);
  });
  test('existing paths and traversal are rejected without overwriting',
      () async {
    await library.createFolder('A');
    await expectLater(library.createFolder('A'), throwsStateError);
    for (final name in ['../escape', 'a/b', '.', 'download.db', 'CON', '']) {
      await expectLater(library.createFolder(name), throwsArgumentError);
    }
    expect(library.folders().length, 2);
  });
  test(
      'copy retains original bytes and independent rows; repeated target is idempotent',
      () async {
    final a = await library.createFolder('A'),
        b = await library.createFolder('B');
    final source = await seed(a);
    await library.transfer(source, b.id, move: false);
    expect(File(source.path).readAsStringSync(), 'original');
    expect(library.copiesOf(source.id).length, 2);
    final repeated = await library.transfer(source, b.id, move: true);
    expect(repeated.skipped, isTrue);
    expect(File(source.path).existsSync(), isTrue,
        reason: 'a new move to an already existing target must not delete A');
  });
  test('move publishes target bytes and record before removing source',
      () async {
    final a = await library.createFolder('A'),
        b = await library.createFolder('B');
    final source = await seed(a);
    final observed = PixivLibrary(library.root, afterStage: (_, stage) {
      if (stage == 'committed') {
        expect(File(source.path).existsSync(), isTrue);
        expect(library.find(b.id, source.id), isNotNull);
      }
    });
    await observed.transfer(source, b.id, move: true);
    expect(library.find(a.id, source.id), isNull);
    expect(File(source.path).existsSync(), isFalse);
    expect(File(library.find(b.id, source.id)!.path).readAsStringSync(),
        'original');
  });
  for (final stage in ['prepared', 'published', 'committed', 'cleaning']) {
    test('move recovers after interruption at $stage', () async {
      final a = await library.createFolder('A'),
          b = await library.createFolder('B');
      final source = await seed(a, directory: true, name: 'old_work');
      final interrupted = PixivLibrary(library.root, afterStage: (_, s) {
        if (s == stage) throw StateError('simulated shutdown');
      });
      await expectLater(
          interrupted.transfer(source, b.id, move: true), throwsStateError);
      final pending = library.pending().single;
      await PixivLibrary(library.root).resume(pending['id'] as String);
      expect(library.pending(), isEmpty);
      expect(library.find(a.id, source.id), isNull);
      expect(
          File(p.join(library.find(b.id, source.id)!.path, '1.png'))
              .readAsStringSync(),
          'original');
    });
  }
  test('same work with different target content is never overwritten',
      () async {
    final a = await library.createFolder('A'),
        b = await library.createFolder('B');
    final source = await seed(a);
    final other = await seed(b, data: 'different');
    await expectLater(
        library.transfer(source, b.id, move: true), throwsStateError);
    expect(File(other.path).readAsStringSync(), 'different');
    expect(library.copiesOf(source.id).length, 2);
  });
  test(
      'new source files stop cleanup instead of deleting untransferred content',
      () async {
    final a = await library.createFolder('A'),
        b = await library.createFolder('B');
    final source = await seed(a, directory: true, name: 'old_work');
    final changed = PixivLibrary(library.root, afterStage: (_, stage) {
      if (stage == 'committed') {
        File(p.join(source.path, 'new.png')).writeAsStringSync('new');
      }
    });
    await expectLater(
        changed.transfer(source, b.id, move: true), throwsStateError);
    expect(File(p.join(source.path, 'new.png')).readAsStringSync(), 'new');
    expect(File(p.join(source.path, '1.png')).existsSync(), isTrue);
    expect(library.find(a.id, source.id), isNotNull);
  });
  test('keep contents moves to main root then removes empty folder', () async {
    final a = await library.createFolder('A');
    await seed(a);
    await library.setDefault(a.id);
    await library.removeFolder(a.id, keepWorks: true, useTrash: true);
    expect(library.find('root', 'pixiv1'), isNotNull);
    expect(library.folders().length, 1);
    expect(library.defaultFolder.isRoot, isTrue);
    expect(Directory(a.path).existsSync(), isFalse);
  });
  test('unknown files prevent removal of folder after works returned',
      () async {
    final a = await library.createFolder('A');
    await seed(a);
    await File(p.join(a.path, 'notes.txt')).writeAsString('keep me');
    await expectLater(
        library.removeFolder(a.id, keepWorks: true, useTrash: true),
        throwsStateError);
    expect(File(p.join(a.path, 'notes.txt')).readAsStringSync(), 'keep me');
    expect(library.folder(a.id).id, a.id);
  });
  test('whole folder trash and restore retain DB and folder ID', () async {
    final a = await library.createFolder('A');
    await seed(a);
    await library.removeFolder(a.id, keepWorks: false, useTrash: true);
    expect(Directory(a.path).existsSync(), isFalse);
    final trashed = library.trashedFolders().single;
    await library.restoreFolder(trashed['id'] as String);
    expect(library.folder(a.id).libraryId, a.libraryId);
    expect(File(library.find(a.id, 'pixiv1')!.path).readAsStringSync(),
        'original');
  });
  test('root deletion and leased folder mutation are refused', () async {
    await expectLater(
        library.removeFolder('root', keepWorks: false, useTrash: false),
        throwsStateError);
    final a = await library.createFolder('A');
    final lease = library.acquireLease(a.id);
    try {
      await expectLater(library.rename(a.id, 'B'), throwsStateError);
    } finally {
      PixivLibrary.releaseLease(lease);
    }
    expect(Directory(a.path).existsSync(), isTrue);
  });
  test('corrupt database is preserved on open failure', () async {
    final root = await Directory(p.join(workspace.path, 'broken')).create();
    final db = File(p.join(root.path, 'download.db'));
    await db.writeAsString('valuable broken data');
    expect(() => PixivLibrary.openDownloads(root.path), throwsA(anything));
    expect(db.readAsStringSync(), 'valuable broken data');
  });
  test(
      'batch persists unstarted work and resumes without repeating completed items',
      () async {
    final a = await library.createFolder('batch A');
    final b = await library.createFolder('batch B');
    final first = await seed(a, id: 'pixiv101', name: 'first.png');
    final second = await seed(a, id: 'pixiv102', name: 'second.png');
    final batch = library.createBatch([first, second], b.id, move: false);
    var stop = false;
    await library.runBatch(batch,
        shouldStop: () => stop,
        onProgress: (_, __, ___, ____, _____) {
          stop = true;
        });
    expect(library.find(b.id, first.id), isNotNull);
    expect(library.find(b.id, second.id), isNull);
    await PixivLibrary(library.root).resume(batch);
    expect(library.find(b.id, second.id), isNotNull);
    expect(library.records(b).length, 2);
    expect(library.records(a).length, 2);
    expect(library.pending(), isEmpty);
  });
  test(
      'folder creation recovers after persisted intent without losing its identity',
      () async {
    final interrupted = PixivLibrary(library.root, afterStage: (_, stage) {
      if (stage == 'prepared') throw StateError('shutdown');
    });
    await expectLater(interrupted.createFolder('Recover'), throwsStateError);
    final operation = library.pending().single;
    await library.resume(operation['id'] as String);
    expect(library.folders().any((f) => f.name == 'Recover'), isTrue);
    expect(library.pending(), isEmpty);
  });
  test('whole-folder trash recovers after quarantine commit', () async {
    final a = await library.createFolder('Trash');
    await seed(a);
    final interrupted = PixivLibrary(library.root, afterStage: (_, stage) {
      if (stage == 'quarantined') throw StateError('shutdown');
    });
    await expectLater(
        interrupted.removeFolder(a.id, keepWorks: false, useTrash: true),
        throwsStateError);
    await library.resume(library.pending().single['id'] as String);
    expect(library.trashedFolders(), hasLength(1));
    await library
        .restoreFolder(library.trashedFolders().single['id'] as String);
    expect(library.find(a.id, 'pixiv1'), isNotNull);
  });
  test(
      'recreating a deleted folder name never overwrites its recoverable old identity',
      () async {
    final a = await library.createFolder('Same');
    await seed(a);
    await library.removeFolder(a.id, keepWorks: false, useTrash: true);
    final b = await library.createFolder('Same');
    expect(b.id, isNot(a.id));
    await expectLater(
        library.restoreFolder(library.trashedFolders().single['id'] as String),
        throwsStateError);
    expect(library.folder(b.id).id, b.id);
    expect(library.trashedFolders(), hasLength(1));
  });

  test('copied child database with another folder identity is rejected', () async {
    final a = await library.createFolder('A');
    final b = await library.createFolder('B');
    await File(p.join(a.path, 'download.db')).copy(p.join(b.path, 'download.db'));
    expect(() => library.folder(b.id), throwsStateError);
    expect(library.folder(a.id).id, a.id);
  });
  test('return-to-root cleanup resumes after metadata stage interruption', () async {
    final a = await library.createFolder('Return'); await seed(a);
    final interrupted = PixivLibrary(library.root, afterStage: (_, stage) {
      if (stage == 'metadata') throw StateError('shutdown');
    });
    await expectLater(interrupted.removeFolder(a.id, keepWorks: true, useTrash: true), throwsStateError);
    final operation = library.pending().single;
    await library.resume(operation['id'] as String);
    expect(library.find('root', 'pixiv1'), isNotNull);
    expect(Directory(a.path).existsSync(), isFalse);
    expect(library.pending(), isEmpty);
  });
  test('rename recovers from intent and preserves stable identity', () async {
    final a = await library.createFolder('Old'); await seed(a);
    final interrupted = PixivLibrary(library.root, afterStage: (_, stage) {
      if (stage == 'prepared') throw StateError('shutdown');
    });
    await expectLater(interrupted.rename(a.id, 'New'), throwsStateError);
    await library.resume(library.pending().single['id'] as String);
    expect(library.folder(a.id).name, 'New');
    expect(File(library.find(a.id, 'pixiv1')!.path).readAsStringSync(), 'original');
  });

  test('both invalid policies default to ask independently', () {
    expect(normalizePixivTransferPolicy('delete'), 'ask');
    expect(normalizePixivFolderDeletePolicy('copy'), 'ask');
    expect(normalizePixivTransferPolicy('move'), 'move');
    expect(normalizePixivFolderDeletePolicy('keep'), 'keep');
  });

  // 074 §4 P1-1：M3 的全量读遍数从 8 降到 4。
  //
  // 口径（074 §7）：`snapshotOf` 调用次数 + `removeSnapshot` 调用次数。
  // `matchesSnapshot` 不单独计数（它内部就调 `snapshotOf`）。
  // 保留的 4 个点各是不同 stage 分支的唯一检查：
  //   `snapshotOf(source)`（transfer 入口）、`:529`（prepared 段目标确认）、
  //   `:569`（committed/cleaning 段删源前目标复核）、`removeSnapshot`。
  group('074 P1-1：M3 读放大 8 → 4 遍', () {
    test('一次 move 只产生 4 遍全量读', () async {
      final a = await library.createFolder('A');
      final b = await library.createFolder('B');
      final source = await seed(a, directory: true, name: 'old_work');
      PixivLibrary.debugResetCounters();

      await library.transfer(source, b.id, move: true);

      expect(PixivLibrary.debugFullReadPasses, 4,
          reason: '改动前是 8 遍：快照 1 + copySnapshot 内源校验 1 + staging 1 + '
              '目标确认 3 + 源复核 1 + removeSnapshot 1；删掉重复的后应剩 4');
      expect(PixivLibrary.debugSnapshotCalls, 3);
      expect(PixivLibrary.debugRemoveSnapshotCalls, 1);
    });

    test('从 committed 续跑时仍有删源前的目标复核（:569 不能删）', () async {
      final a = await library.createFolder('A');
      final b = await library.createFolder('B');
      final source = await seed(a, directory: true, name: 'old_work');
      final interrupted = PixivLibrary(library.root, afterStage: (_, stage) {
        if (stage == 'committed') throw StateError('simulated shutdown');
      });
      await expectLater(
          interrupted.transfer(source, b.id, move: true), throwsStateError);
      // 目标被改坏：从 committed 续跑必须靠 `:569` 拦住，保住源。
      final target = library.find(b.id, source.id)!;
      await File(p.join(target.path, '1.png')).writeAsString('damaged');
      await expectLater(
          PixivLibrary(library.root)
              .resume(library.pending().single['id'] as String),
          throwsStateError);
      expect(File(p.join(source.path, '1.png')).readAsStringSync(), 'original');
    });

    test('从 cleaning 续跑时仍会删源（不重复搬）', () async {
      final a = await library.createFolder('A');
      final b = await library.createFolder('B');
      final source = await seed(a, directory: true, name: 'old_work');
      final interrupted = PixivLibrary(library.root, afterStage: (_, stage) {
        if (stage == 'cleaning') throw StateError('simulated shutdown');
      });
      await expectLater(
          interrupted.transfer(source, b.id, move: true), throwsStateError);
      await PixivLibrary(library.root)
          .resume(library.pending().single['id'] as String);
      expect(File(source.path).existsSync(), isFalse);
      expect(library.pending(), isEmpty);
    });

    test('copySnapshot 返回写出的那份 digest，可直接与快照比对（不再读 staging）',
        () async {
      final a = await library.createFolder('A');
      final source = await seed(a, directory: true, name: 'work');
      final snapshot = await PixivLibrary.snapshotOf(source.path);
      final staging = p.join(workspace.path, 'staging_copy');

      final written =
          await PixivLibrary.copySnapshot(source.path, staging, snapshot);

      expect(PixivLibrary.snapshotMatches(snapshot, written), isTrue);
      expect((written['files'] as Map)['1.png'], isA<Map>());
      expect(((written['files'] as Map)['1.png'] as Map)['size'], 8);
    });

    test('074 P1-1：复制期间源变化仍被检出（1066 下沉到逐文件比对）', () async {
      final a = await library.createFolder('A');
      final source = await seed(a, directory: true, name: 'work');
      final snapshot = await PixivLibrary.snapshotOf(source.path);
      // 快照之后改源：删掉 1066 不等于丢 guard，copySnapshot 自己必须发现。
      await File(p.join(source.path, '1.png')).writeAsString('changed bytes');

      await expectLater(
        PixivLibrary.copySnapshot(
            source.path, p.join(workspace.path, 'staging_bad'), snapshot),
        throwsStateError,
      );
    });
  });

  // 074 §4 P1-2：batch journal 每 K 条写一次 + 结束写一次。
  //
  // **只降频率，不降内容**：每次写出去的 items 必须是完整的全量数组。
  group('074 P1-2：M3 batch journal 增量写', () {
    Future<List<PixivRecord>> seedMany(PixivFolder folder, int count) async {
      final records = <PixivRecord>[];
      for (var i = 0; i < count; i++) {
        records.add(await seed(folder,
            id: 'pixiv${i.toString().padLeft(4, '0')}',
            name: 'file_$i.png',
            data: 'data-$i'));
      }
      return records;
    }

    List<Map> batchItems(PixivLibrary library, String batchId) {
      final row = library.pending().firstWhere((r) => r['id'] == batchId);
      final data =
          jsonDecode(row['payload'] as String) as Map<String, dynamic>;
      return (data['items'] as List).cast<Map>();
    }

    test('n=100 时 batch 写次数是 n/K+1（K=20），不是 O(n²)', () async {
      final a = await library.createFolder('A');
      final b = await library.createFolder('B');
      final records = await seedMany(a, 100);
      final batch = library.createBatch(records, b.id, move: false);
      PixivLibrary.debugResetCounters();

      await library.runBatch(batch);

      expect(PixivLibrary.debugJournalWrites, equals(6),
          reason: '100/20 + 1 = 6；改动前是 100 次');
      expect(library.records(b).length, 100);
    });

    test('中断后 journal 里的 items 总数不缩水（禁止只写前 K 条）', () async {
      final a = await library.createFolder('A');
      final b = await library.createFolder('B');
      final records = await seedMany(a, 100);
      final batch = library.createBatch(records, b.id, move: false);

      var processed = 0;
      await library.runBatch(batch, onProgress: (_, __, ___, ____, _____) {
        processed++;
      }, shouldStop: () => processed >= 21);

      final items = batchItems(library, batch);
      expect(items.length, 100,
          reason: 'items 被截断会让剩余条目被标 complete 后永远不再搬（静默丢数据）');
      final done = items
          .where((e) => e['status'] == 'success' || e['status'] == 'skipped')
          .length;
      expect(done, lessThan(100), reason: '这次是中断，不该全部完成');
      expect(done, greaterThanOrEqualTo(20), reason: '至少写过一次中间状态');

      await PixivLibrary(library.root).resume(batch);
      expect(library.pending(), isEmpty);
      expect(library.records(b).length, 100, reason: '尾部条目必须全部补搬');
      // `runBatch` 结束后会 `maintain()`：完成行的 payload 被压成 receipt。
      // 用 receipt 的 `total` 断言"完成面是 100"——它同样能拦"只写前 K 条"
      // （items 被截断时 total 会变成 20 而不是 100）。
      final db = sqlite3.open(library.dbPath, mode: OpenMode.readOnly);
      try {
        final row = db
            .select("SELECT payload FROM pixiv_operations WHERE id=?", [batch])
            .single;
        final receipt = jsonDecode(row['payload'] as String) as Map;
        expect(receipt['total'], 100, reason: 'batch receipt 的总数不能缩水');
        expect(receipt['succeeded'], 100);
      } finally {
        db.dispose();
      }
    });
  });

  // 074 §4 P2：M3 接入统一迁移进度（条数 + journal 阶段）。
  test('074 P2：M3 批次任务上报 MigrationProgress（条数 + stage）', () async {
    final a = await library.createFolder('A');
    final b = await library.createFolder('B');
    final first = await seed(a, id: 'pixiv101', name: 'first.png');
    final second = await seed(a, id: 'pixiv102', name: 'second.png');
    final batch = library.createBatch([first, second], b.id, move: false);

    final controller = MigrationTaskController.instance;
    final stages = <String>[];
    final completed = <int>[];
    void listener() {
      final progress = controller.progress;
      if (progress == null) return;
      stages.add(progress.stage);
      completed.add(progress.completed);
    }

    controller.addListener(listener);
    addTearDown(() => controller.removeListener(listener));

    await library.runBatch(batch);

    expect(stages, contains('batch'));
    expect(completed, contains(2), reason: '条数进度必须到 items.length');
    expect(controller.isRunning, isFalse);
  });

  // 077 P1：copySnapshot 的字节回调是同一遍复制的计数，不多读一遍。
  test('077：copySnapshot onBytes 单调、最后 processed==total、不多读', () async {
    final a = await library.createFolder('A');
    final record = await seed(a,
        id: 'pixiv201', name: 'dir', data: 'original', directory: true);
    await File(p.join(record.path, '2.png')).writeAsString('two');
    final snapshot = await PixivLibrary.snapshotOf(record.path);
    final callsBefore = PixivLibrary.debugSnapshotCalls;
    final reports = <({int processed, int total, String file, int fp, int ft})>[];
    await PixivLibrary.copySnapshot(
      record.path,
      p.join(workspace.path, 'copy_out'),
      snapshot,
      onBytes: (processed, total, file, fp, ft) => reports.add(
        (processed: processed, total: total, file: file, fp: fp, ft: ft),
      ),
    );

    expect(PixivLibrary.debugSnapshotCalls, callsBefore,
        reason: '回调不能触发 snapshotOf 再读一遍');
    expect(reports, isNotEmpty);
    for (var i = 1; i < reports.length; i++) {
      expect(reports[i].processed,
          greaterThanOrEqualTo(reports[i - 1].processed));
    }
    expect(reports.last.processed, reports.last.total);
    expect(reports.last.total, greaterThan(0));
    expect(reports.map((r) => r.file), containsAll(<String>['1.png', '2.png']));
  });

  // 077 P1：M3 batch 多文件作品换文件时，整体比例用条目累计 p/t 不回退。
  test('077：M3 batch 多文件作品 overallFraction/processedBytes 单调', () async {
    final a = await library.createFolder('A');
    final b = await library.createFolder('B');
    final first = await seed(a,
        id: 'pixiv301', name: 'dir1', data: 'one', directory: true);
    await File(p.join(first.path, '2.png')).writeAsString('two');
    final second = await seed(a,
        id: 'pixiv302', name: 'dir2', data: 'one', directory: true);
    await File(p.join(second.path, '2.png')).writeAsString('two');
    final batch = library.createBatch([first, second], b.id, move: false);

    final controller = MigrationTaskController.instance;
    final fractions = <double>[];
    final processed = <int>[];
    final currentBytes = <int>[];
    void listener() {
      final progress = controller.progress;
      if (progress == null) return;
      if (progress.stage != 'batch' && progress.stage != 'transfer') return;
      final fraction = progress.displayFraction;
      if (fraction != null) fractions.add(fraction);
      processed.add(progress.processedBytes);
      currentBytes.add(progress.currentEntryBytes);
    }

    controller.addListener(listener);
    addTearDown(() => controller.removeListener(listener));
    await library.runBatch(batch);

    for (var i = 1; i < fractions.length; i++) {
      expect(fractions[i], greaterThanOrEqualTo(fractions[i - 1]),
          reason: '换文件时 overallFraction 不能回退');
    }
    for (var i = 1; i < processed.length; i++) {
      expect(processed[i], greaterThanOrEqualTo(processed[i - 1]),
          reason: 'processedBytes 必须跨条目单调');
    }
    expect(processed.last, greaterThan(0));
    expect(currentBytes.any((value) => value > 0), isTrue,
        reason: '当前文件字节必须上报');
    expect(controller.isRunning, isFalse);
  });
}
