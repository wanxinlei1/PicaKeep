import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/download_media_visibility.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:picakeep/foundation/migration_fast_copy.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'support/cover_lifecycle_fixture.dart';

final class _HoldRootAccess extends IOOverrides {
  _HoldRootAccess(this.root, this.entered, this.release);
  final String root;
  final Completer<void> entered;
  final Future<void> release;

  @override
  Directory createDirectory(String path) {
    final actual = super.createDirectory(path);
    return p.equals(path, root)
        ? _HeldDirectory(actual, entered, release)
        : actual;
  }
}

final class _HeldDirectory implements Directory {
  _HeldDirectory(this.actual, this.entered, this.release);
  final Directory actual;
  final Completer<void> entered;
  final Future<void> release;

  @override
  Future<bool> exists() async {
    if (!entered.isCompleted) entered.complete();
    await release;
    return actual.exists();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _FailAfterResuming
    implements DownloadManagerLifecycle, DownloadManagerMigrationSuspension {
  _FailAfterResuming(this.delegate);
  final DownloadManagerLifecycle delegate;

  @override
  String? get path => delegate.path;

  @override
  void dispose() => delegate.dispose();

  @override
  Future<void> init() => delegate.init();

  @override
  Future<void Function()> suspendMigrationReads() async {
    final resume = await (delegate as DownloadManagerMigrationSuspension)
        .suspendMigrationReads();
    return () {
      resume();
      throw StateError('read lease release failed');
    };
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
  }
  final manager = DownloadManager();
  final controller = DownloadMigrationController.instance;
  final savedSettings = List<String>.of(appdata.settings);
  late Directory workspace;
  late String from;
  late String to;
  late Completer<void> copyEntered;
  late Completer<void> releaseCopy;
  final commits = <bool>[];
  var reopenOnUnlock = true;
  var fixture = 0;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk_manager_suspend_');
    await App.init(
      dataPathOverride: p.join(workspace.path, 'data'),
      cachePathOverride: p.join(workspace.path, 'cache'),
    );
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    from = p.join(workspace.path, 'old-${fixture++}');
    to = p.join(workspace.path, 'new-$fixture');
    final page = File(p.join(from, 'comic', '1.bin'));
    await page.parent.create(recursive: true);
    await page.writeAsBytes(List<int>.filled(8192, 0x41));
    final db = sqlite3.open(p.join(from, 'download.db'));
    try {
      db.execute('CREATE TABLE download (id TEXT PRIMARY KEY, title TEXT, '
          'subtitle TEXT, time INT, directory TEXT, size REAL, json TEXT)');
      db.execute('INSERT INTO download VALUES (?,?,?,?,?,?,?)', [
        'book-id',
        'Book',
        '',
        1700000000000,
        'comic',
        1.0,
        jsonEncode({
          'sourceKey': 'local',
          'id': 'book-id',
          'name': 'Book',
          'chapters': {'1': 'Chapter'},
          'downloadedEps': [0],
        }),
      ]);
    } finally {
      db.dispose();
    }
    manager.dispose();
    downloadManagerLifecycle = null;
    appdata.settings[22] = from;
    await manager.init();
    commits.clear();
    reopenOnUnlock = true;
    copyEntered = Completer<void>();
    releaseCopy = Completer<void>();
    debugDownloadMigrationRunner = null;
    debugFastCopyEnabled = true;
    debugFastCopyFileFails = null;
    debugMigrationSpaceProbe = (_) async => 1024 * 1024 * 1024;
    debugMigrationConcurrencyOverride = 0;
    debugResetDownloadMediaVisibility();
    await controller.loadPending();
    await controller.setLowStorageMode(false);
    await controller.retainPendingRootSwitchDone();
    // This hook pauses a real file copy in the local diagnostic mode. Separate
    // production-worker tests cover isolate dispatch; no fake migration runner
    // bypasses the controller's barrier or the real manager in this regression.
    debugFastCopyReadProbe = (input, buffer, maxBytes) async {
      if (!copyEntered.isCompleted) {
        copyEntered.complete();
        await releaseCopy.future;
      }
      return input.readInto(buffer, 0, maxBytes);
    };
    downloadMigrationAcquireWriteBarrier = (
            {required String from, required String to}) async =>
        (committed) async {
          commits.add(committed);
          // Queue resumption may await ordinary init. The read barrier must
          // already be released, including after an activation failure.
          if (reopenOnUnlock) await manager.init();
        };
  });

  tearDown(() async {
    if (!releaseCopy.isCompleted) releaseCopy.complete();
    manager.dispose();
    downloadManagerLifecycle = null;
    downloadMigrationAcquireWriteBarrier = null;
    debugFastCopyReadProbe = null;
    debugMigrationSpaceProbe = null;
    debugResetDownloadMediaVisibility();
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    await workspace.delete(recursive: true);
  });

  Future<bool> activate(DownloadMigrationResult result) async {
    expect(manager.hasDatabase, isFalse);
    appdata.settings[22] = to;
    await downloadManagerLifecycle!.init();
    expect(manager.dbFilePath, '$to/download.db');
    expect(manager.debugRecordCount, 1);
    return true;
  }

  test(
      'passive init and list wait through copy while controlled activation opens',
      () async {
    final migration =
        controller.start(from: from, to: to, activateTarget: activate);
    await copyEntered.future;
    expect(manager.hasDatabase, isFalse);
    var initialized = false;
    var listed = false;
    final passiveInit = manager.init().then((_) => initialized = true);
    final passiveList = manager.getAllAsync().then((items) {
      listed = true;
      return items;
    });
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(initialized, isFalse);
    expect(listed, isFalse);
    expect(manager.hasDatabase, isFalse,
        reason: 'The MePage count must not reopen the database during copy');
    releaseCopy.complete();

    final result = await migration.timeout(const Duration(seconds: 10));
    await passiveInit;
    expect((await passiveList).single.id, 'book-id');
    expect(result!.failures, isEmpty);
    expect(commits, [true]);
    expect(manager.path, to);
    expect(await File(p.join(to, 'comic', '1.bin')).length(), 8192);
    expect(controller.isRunning, isFalse);
  });

  test('activation error reopens the old database and releases waiting counts',
      () async {
    final migration = controller.start(
      from: from,
      to: to,
      activateTarget: (_) async => throw StateError('activation failed'),
    );
    final failure = expectLater(migration, throwsStateError);
    await copyEntered.future;
    var initialized = false;
    final passive = manager.init().then((_) => initialized = true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(initialized, isFalse);
    releaseCopy.complete();
    await failure.timeout(const Duration(seconds: 10));
    await passive;
    expect(commits, [false]);
    expect(manager.path, from);
    expect(manager.hasDatabase, isTrue);
    expect(controller.pending, isNotNull);
    expect(controller.isRunning, isFalse);
  });

  test('failed final reopen still releases readers and the write barrier',
      () async {
    reopenOnUnlock = false;
    final invalidRoot =
        File(p.join(workspace.path, 'not-a-directory-$fixture'));
    await invalidRoot.writeAsString('file');
    final migration = controller.start(
      from: from,
      to: to,
      activateTarget: (_) async {
        appdata.settings[22] = invalidRoot.path;
        return true;
      },
    );
    final failedMigration =
        expectLater(migration, throwsA(isA<FileSystemException>()));
    await copyEntered.future;
    final waiting = manager.init();
    final failedReader =
        expectLater(waiting, throwsA(isA<FileSystemException>()));
    releaseCopy.complete();
    await failedMigration.timeout(const Duration(seconds: 10));
    await failedReader.timeout(const Duration(seconds: 10));
    expect(commits, [false]);
    expect(controller.pending, isNotNull);
    expect(controller.lastAbort, isNotNull);
    expect(controller.isRunning, isFalse);

    appdata.settings[22] = from;
    await manager.init().timeout(const Duration(seconds: 2));
    expect(manager.hasDatabase, isTrue,
        reason: 'No suspension may survive failure');
  });

  test('suspension drains an init that already reached path IO before closing',
      () async {
    manager.dispose();
    final entered = Completer<void>();
    final release = Completer<void>();
    final initializing = IOOverrides.runWithIOOverrides(
      manager.init,
      _HoldRootAccess(from, entered, release.future),
    );
    await entered.future;
    final migration =
        controller.start(from: from, to: to, activateTarget: activate);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(copyEntered.isCompleted, isFalse,
        reason: 'Copy must wait for the already-started init to drain');
    release.complete();
    await initializing;
    await copyEntered.future;
    expect(manager.hasDatabase, isFalse,
        reason: 'The drained init is closed before copying starts');
    releaseCopy.complete();
    expect((await migration.timeout(const Duration(seconds: 10)))!.failures,
        isEmpty);
    expect(commits, [true]);
  });

  test(
      'read lease release failure still releases the write barrier as uncommitted',
      () async {
    downloadManagerLifecycle = _FailAfterResuming(downloadManagerLifecycle!);
    final migration =
        controller.start(from: from, to: to, activateTarget: activate);
    final failed = expectLater(migration, throwsStateError);
    await copyEntered.future;
    final waiting = manager.init();
    releaseCopy.complete();
    await failed.timeout(const Duration(seconds: 10));
    await waiting.timeout(const Duration(seconds: 2));
    expect(commits, [false]);
    expect(controller.pending, isNotNull);
    expect(controller.lastAbort, isNotNull);
    expect(controller.isRunning, isFalse);
    expect(manager.hasDatabase, isTrue);
  });

  test('suspension drains and invalidates an existing background list',
      () async {
    final oldList = manager.getAllAsync();
    final lifecycle = downloadManagerLifecycle!;
    final resume = await (lifecycle as DownloadManagerMigrationSuspension)
        .suspendMigrationReads();
    try {
      expect(await oldList, isEmpty);
      manager.dispose();
      var listed = false;
      final nextList = manager.getAllAsync().then((items) {
        listed = true;
        return items;
      });
      await lifecycle.init();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(listed, isFalse);
      resume();
      expect((await nextList).single.id, 'book-id');
    } finally {
      resume(); // Release is idempotent, including recovery/error cleanup.
    }
  });
}
