import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/download_media_visibility.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:picakeep/foundation/migration_fast_copy.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Lifecycle implements DownloadManagerLifecycle {
  _Lifecycle(this.path, this.events);

  @override
  String? path;
  final List<String> events;
  bool isOpen = true;
  int? rows;
  Object? nextInitError;

  @override
  void dispose() {
    events.add('close');
    isOpen = false;
  }

  @override
  Future<void> init() async {
    path = appdata.settings[22];
    events.add('init:${p.basename(path!)}');
    final error = nextInitError;
    nextInitError = null;
    if (error != null) {
      isOpen = false;
      throw error;
    }
    rows = await downloadDatabaseRowCount(path!);
    if (rows == null) {
      throw StateError('Active download database is unreadable');
    }
    isOpen = true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll')),
    );
  }

  final controller = DownloadMigrationController.instance;
  late Directory workspace;
  late String from;
  late String to;
  late String previousRoot;
  late _Lifecycle lifecycle;
  late List<String> events;
  var barrierHeld = false;
  final commits = <bool>[];

  setUp(() async {
    previousRoot = appdata.settings[22];
    SharedPreferences.setMockInitialValues({});
    workspace = await Directory.systemTemp.createTemp('pk_migration_tx_');
    from = p.join(workspace.path, 'old');
    to = p.join(workspace.path, 'new');
    events = [];
    commits.clear();
    barrierHeld = false;
    debugDownloadMigrationRunner = null;
    debugFastCopyEnabled = true;
    debugFastCopyFileFails = null;
    debugFastCopyReadProbe = null;
    debugTrackFileCopyInFlight = false;
    debugFastCopyExecutionModeOverride = null;
    debugFastCopyLastExecutionMode = null;
    debugMigrationConcurrencyOverride = 0;
    debugMigrationEntryFails = null;
    debugMigrationAfterCopyPublish = null;
    debugMigrationDirectorySummaryProbe = null;
    debugMigrationFileSizeProbe = null;
    debugMigrationSpaceProbe = (_) async => 1024 * 1024 * 1024;
    debugResetDownloadMediaVisibility();
    debugResetRenameDiagnostics();
    await controller.loadPending();
    await controller.setLowStorageMode(false);
    await controller.retainPendingRootSwitchDone();

    for (final name in ['A', 'B']) {
      final file = File(p.join(from, name, '1.bin'));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(List<int>.filled(8192, name.codeUnitAt(0)));
    }
    final db = sqlite3.open(p.join(from, 'download.db'));
    try {
      db.execute('CREATE TABLE download (id TEXT PRIMARY KEY, title TEXT, '
          'subtitle TEXT, time INT, directory TEXT, size REAL, json TEXT)');
      for (final name in ['A', 'B']) {
        db.execute('INSERT INTO download VALUES (?,?,?,?,?,?,?)',
            [name, name, '', 0, name, 1, '{}']);
      }
    } finally {
      db.dispose();
    }
    appdata.settings[22] = from;
    lifecycle = _Lifecycle(from, events);
    downloadManagerLifecycle = lifecycle;
    final fixtureFrom = from;
    final fixtureTo = to;
    downloadMigrationAcquireWriteBarrier =
        ({required String from, required String to}) async {
      expect(from, fixtureFrom);
      expect(to, fixtureTo);
      expect(lifecycle.isOpen, isTrue);
      events.add('barrier');
      barrierHeld = true;
      return (committed) async {
        expect(barrierHeld, isTrue);
        if (committed) {
          expect(lifecycle.isOpen, isTrue,
              reason: 'Committed writes resume only after database reopen');
        }
        events.add('unlock:$committed');
        commits.add(committed);
        barrierHeld = false;
      };
    };
  });

  tearDown(() async {
    downloadMigrationOnVerifiedMove = null;
    downloadMigrationAcquireWriteBarrier = null;
    downloadManagerLifecycle = null;
    debugFastCopyFileFails = null;
    debugFastCopyExecutionModeOverride = null;
    debugMigrationSpaceProbe = null;
    debugResetDownloadMediaVisibility();
    appdata.settings[22] = previousRoot;
    await workspace.delete(recursive: true);
  });

  Future<void> expectContentAtTargetAndCleanSource() async {
    for (final name in ['A', 'B']) {
      expect(await File(p.join(to, name, '1.bin')).readAsBytes(),
          List<int>.filled(8192, name.codeUnitAt(0)));
      expect(await Directory(p.join(from, name)).exists(), isFalse);
    }
    expect(await File(p.join(from, 'download.db')).exists(), isTrue,
        reason: 'Migration keeps the original record database');
    expect(await downloadDatabaseRowCount(to), 2);
  }

  test(
      'real migration holds barrier through background copy, cleanup and commit',
      () async {
    final rebound = <(String, String)>[];
    downloadMigrationOnVerifiedMove = (oldRoot, newRoot) async {
      expect(lifecycle.isOpen, isTrue);
      expect(appdata.settings[22], newRoot);
      await expectContentAtTargetAndCleanSource();
      rebound.add((oldRoot, newRoot));
    };
    final result = await controller.start(
      from: from,
      to: to,
      activateTarget: (result) async {
        expect(events.take(2), ['barrier', 'close']);
        expect(barrierHeld, isTrue);
        expect(lifecycle.isOpen, isFalse);
        expect(appdata.settings[22], from);
        expect(controller.pending, isNotNull,
            reason: 'A crash during activation must retain the root switch');
        expect(controller.pending!.databasePending, isTrue);
        expect(result.databaseSettled, isTrue);
        expect(downloadRenameDiagnostics.fastCopyUsed, isTrue);
        expect(debugFastCopyLastExecutionMode,
            FastCopyExecutionMode.backgroundIsolate);
        await expectContentAtTargetAndCleanSource();
        events.add('activate');
        appdata.settings[22] = to;
        await lifecycle.init();
        return true;
      },
    );

    expect(result, isNotNull);
    expect(result!.failures, isEmpty);
    expect(events, [
      'barrier',
      'close',
      'activate',
      'init:new',
      'init:new',
      'unlock:true'
    ]);
    expect(commits, [true]);
    expect(rebound, [(from, to)]);
    expect(barrierHeld, isFalse);
    expect(lifecycle.path, to);
    expect(lifecycle.rows, 2);
    expect(await controller.loadPending(), isNull);
  });

  test('copy failure keeps source, skips activation and reopens old DB',
      () async {
    var activations = 0;
    // The fault seam deliberately uses local execution, while still running the
    // real controller/engine and write barrier rather than an injected runner.
    debugFastCopyFileFails = (rel) => p.split(rel).first == 'B';
    final result = await controller.start(
      from: from,
      to: to,
      activateTarget: (_) async {
        activations++;
        return true;
      },
    );

    expect(result, isNotNull);
    expect(result!.failures, isNotEmpty);
    expect(downloadRenameDiagnostics.fastCopyUsed, isTrue);
    expect(activations, 0);
    expect(appdata.settings[22], from);
    expect(events, ['barrier', 'close', 'init:old', 'unlock:false']);
    expect(commits, [false]);
    expect(lifecycle.path, from);
    expect(lifecycle.rows, 2);
    for (final name in ['A', 'B']) {
      expect(await File(p.join(from, name, '1.bin')).exists(), isTrue);
    }
    expect((await controller.loadPending())!.failedEntries, contains('B'));
  });

  test('activation refusal preserves root-switch checkpoint before unlock',
      () async {
    final rebound = <(String, String)>[];
    downloadMigrationOnVerifiedMove = (a, b) async => rebound.add((a, b));
    final result = await controller.start(
      from: from,
      to: to,
      activateTarget: (_) async {
        expect(barrierHeld, isTrue);
        expect(appdata.settings[22], from);
        await expectContentAtTargetAndCleanSource();
        events.add('activate:false');
        return false;
      },
    );

    expect(result!.failures, isEmpty);
    expect(appdata.settings[22], from);
    expect(events,
        ['barrier', 'close', 'activate:false', 'init:old', 'unlock:false']);
    expect(commits, [false]);
    expect(rebound, isEmpty);
    final pending = await controller.loadPending();
    expect(pending, isNotNull);
    expect(pending!.from, from);
    expect(pending.to, to);
    expect(pending.databasePending, isTrue);
    expect(pending.failedEntries, isEmpty);
  });

  test(
      'activation exception preserves pending and reopens old DB before unlock',
      () async {
    final error = StateError('Settings write refused');
    await expectLater(
      controller.start(
        from: from,
        to: to,
        activateTarget: (_) async {
          expect(barrierHeld, isTrue);
          await expectContentAtTargetAndCleanSource();
          events.add('activate:throw');
          throw error;
        },
      ),
      throwsA(same(error)),
    );

    expect(appdata.settings[22], from);
    expect(events,
        ['barrier', 'close', 'activate:throw', 'init:old', 'unlock:false']);
    expect(commits, [false]);
    expect(lifecycle.isOpen, isTrue);
    expect(lifecycle.path, from);
    expect(lifecycle.rows, 2);
    final pending = await controller.loadPending();
    expect(pending, isNotNull);
    expect(pending!.from, from);
    expect(pending.to, to);
    expect(pending.databasePending, isTrue);
    expect(controller.isRunning, isFalse);
  });

  test('waiting for write barrier is running, exclusive and cancellable',
      () async {
    final acquire = downloadMigrationAcquireWriteBarrier!;
    final gate = Completer<void>();
    final entered = Completer<void>();
    downloadMigrationAcquireWriteBarrier =
        ({required String from, required String to}) async {
      entered.complete();
      await gate.future;
      return acquire(from: from, to: to);
    };
    var activations = 0;
    final migration = controller.start(
      from: from,
      to: to,
      activateTarget: (_) async {
        activations++;
        return true;
      },
    );
    await entered.future;
    expect(controller.isRunning, isTrue);
    expect(await controller.start(from: from, to: to), isNull);
    expect(await controller.startCopy(from: from, to: to), isNull);
    expect(events, isEmpty,
        reason: 'The database stays open until writes drain');
    expect(await Directory(to).exists(), isFalse);
    controller.requestStop();
    gate.complete();
    final result = await migration;

    expect(result, isNull, reason: 'Stopped before the copy pipeline starts');
    expect(controller.lastAbort?.message, contains('已停止迁移'));
    expect(activations, 0);
    expect(commits, [false]);
    expect(barrierHeld, isFalse);
    expect(lifecycle.isOpen, isTrue);
    expect(controller.isRunning, isFalse);
    expect(appdata.settings[22], from);
    expect(await Directory(to).exists(), isFalse,
        reason: 'Cancelling while draining writes must not create a target');
    for (final name in ['A', 'B']) {
      expect(await File(p.join(from, name, '1.bin')).readAsBytes(),
          List<int>.filled(8192, name.codeUnitAt(0)));
      expect(await File(p.join(to, name, '1.bin')).exists(), isFalse);
    }
  });

  test('final reopen failure keeps pending, releases barrier and permits retry',
      () async {
    final reopenError = StateError('New database handle unavailable');
    await expectLater(
      controller.start(
        from: from,
        to: to,
        activateTarget: (_) async {
          expect(controller.pending, isNotNull);
          expect(barrierHeld, isTrue);
          await expectContentAtTargetAndCleanSource();
          appdata.settings[22] = to;
          await lifecycle.init();
          lifecycle.nextInitError = reopenError;
          return true;
        },
      ),
      throwsA(same(reopenError)),
    );

    expect(commits, [false]);
    expect(barrierHeld, isFalse);
    expect(controller.isRunning, isFalse);
    expect(controller.lastAbort, isNotNull);
    expect(controller.lastAbort!.message, contains('New database handle'));
    final pending = await controller.loadPending();
    expect(pending, isNotNull);
    expect(pending!.databasePending, isTrue);
    expect(pending.to, to);
    await expectContentAtTargetAndCleanSource();

    // Recover the handle, then use the same controller and write barrier to
    // complete the pending switch. No content needs copying a second time.
    await lifecycle.init();
    final retry = await controller.start(
      from: from,
      to: to,
      activateTarget: (_) async {
        expect(barrierHeld, isTrue);
        expect(appdata.settings[22], to);
        expect(controller.pending, isNotNull);
        return true;
      },
    );
    expect(retry, isNotNull);
    expect(retry!.failures, isEmpty);
    expect(commits, [false, true]);
    expect(barrierHeld, isFalse);
    expect(lifecycle.isOpen, isTrue);
    expect(await controller.loadPending(), isNull);
  });
}
