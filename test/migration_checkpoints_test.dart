/// 077 P0/P3：启动注册、冷启动查询、空根无副作用、M2 checkpoint 写设置与守卫。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/migration_checkpoints.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_download_migration.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_locations.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workspace;
  final provider = PathProviderPlatform.instance;
  final saved = List<String>.from(appdata.settings);

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace = await Directory.systemTemp.createTemp('pk77_checkpoints_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDownAll(() async {
    appdata.settings
      ..clear()
      ..addAll(saved);
    PathProviderPlatform.instance = provider;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上 sqlite 句柄可能仍被缓存持有。
    }
  });

  setUp(() {
    final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    if (journal.existsSync()) journal.deleteSync();
    final locations = File(p.join(App.dataPath, 'pixiv_library_locations.json'));
    if (locations.existsSync()) locations.deleteSync();
    final controller = MigrationTaskController.instance;
    final current = controller.current;
    if (current != null) controller.finish(current.id);
    registerMigrationCheckpoints();
  });

  tearDown(() {
    final controller = MigrationTaskController.instance;
    final current = controller.current;
    if (current != null) controller.finish(current.id);
    // 用 fake checkpoint 覆盖真实 kind 后必须恢复，避免污染后续用例。
    registerMigrationCheckpoints();
  });

  test('注册后 M1/M2/M3 冷启动可查；重复注册不抛', () async {
    final root = p.join(workspace.path, 'm1_old');
    await Directory(root).create(recursive: true);
    final db = sqlite3.open(p.join(root, 'download.db'));
    try {
      db.execute(
          'CREATE TABLE download (id TEXT PRIMARY KEY, title TEXT, subtitle TEXT, time INT, directory TEXT, size REAL, json TEXT)');
      db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
        'pixiv1',
        '作品',
        '',
        0,
        'pixiv1.png',
        0,
        jsonEncode({'sourceKey': 'pixiv', 'id': 'pixiv1'}),
      ]);
    } finally {
      db.dispose();
    }
    appdata.settings[22] = root;
    appdata.settings[pixivDownloadDirSettingIndex] = p.join(workspace.path, 'm1_new');

    final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    journal.parent.createSync(recursive: true);
    journal.writeAsStringSync(jsonEncode(<String, dynamic>{
      'from': p.join(workspace.path, 'a'),
      'to': p.join(workspace.path, 'b'),
      'temporary': p.join(workspace.path, 'b.pixiv_pending_x'),
      'stage': 'copy',
    }));

    final libraryRoot = p.join(workspace.path, 'm3_root');
    appdata.settings[pixivDownloadDirSettingIndex] = libraryRoot;
    final library = PixivLibrary(libraryRoot);
    await library.initialize();
    await File(p.join(library.root, 'work.png')).writeAsString('x');
    final db2 = PixivLibrary.openDownloads(library.root);
    try {
      db2.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
        'pixivm3',
        'M3',
        '',
        0,
        'work.png',
        1.0,
        jsonEncode({'sourceKey': 'pixiv', 'id': 'pixivm3'}),
      ]);
    } finally {
      db2.dispose();
    }
    final record = library.find('root', 'pixivm3')!;
    library.createBatch([record], 'root', move: false);

    expect(await MigrationTaskController.instance
        .hasPendingCheckpoint(kPixivLegacyMigrationTaskKind), isTrue);
    expect(await MigrationTaskController.instance
        .hasPendingCheckpoint(kPixivRootMoveTaskKind), isTrue);
    expect(await MigrationTaskController.instance
        .hasPendingCheckpoint(kPixivBatchMigrationTaskKind), isTrue);

    expect(registerMigrationCheckpoints, returnsNormally);
  });

  test('空根上 M3 hasPending 为 false，且不创建目录/download.db', () async {
    final empty = p.join(workspace.path, 'empty_root');
    appdata.settings[pixivDownloadDirSettingIndex] = empty;
    expect(await MigrationTaskController.instance
        .hasPendingCheckpoint(kPixivBatchMigrationTaskKind), isFalse);
    expect(Directory(empty).existsSync(), isFalse);
    expect(File(p.join(empty, 'download.db')).existsSync(), isFalse);
  });

  test('M1/M2 resume 在任意任务运行时抛 StateError，不产生第二个任务', () async {
    final controller = MigrationTaskController.instance;
    final running = controller.begin(kind: 'other', total: 1);
    await expectLater(
        const PixivLegacyMigrationCheckpoint().resume(), throwsStateError);
    await expectLater(
        const PixivRootMoveCheckpoint().resume(), throwsStateError);
    expect(controller.current!.id, running.id);
    expect(controller.isRunning, isTrue);
    controller.finish(running.id);
  });

  test('M2 checkpoint：先存 pending，成功后写 settings[146]', () async {
    final from = p.join(workspace.path, 'm2_from');
    final to = p.join(workspace.path, 'm2_to');
    await Directory(from).create(recursive: true);
    await PixivLibrary(to).initialize();
    final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    journal.parent.createSync(recursive: true);
    journal.writeAsStringSync(jsonEncode(<String, dynamic>{
      'from': from,
      'to': to,
      'temporary': '$to.pixiv_pending_x',
      'stage': 'rebased',
      'libraryId': PixivLibrary(to).folder('root').libraryId,
      'snapshot': <String, Object?>{
        'directory': true,
        'files': <String, Object?>{},
        'directories': <String>[],
      },
    }));

    String? applied;
    await PixivRootMoveCheckpoint(
      applySettings: (value) async => applied = value,
    ).resume();

    expect(journal.existsSync(), isFalse, reason: 'rebased 会删 journal');
    expect(applied, to, reason: '必须用 capture 的 pending.to，不能读已删的 journal');
  });

  test('M2 checkpoint 真实注册：续跑后 settings[146] == pending.to', () async {
    final from = p.join(workspace.path, 'm2_real_from');
    final to = p.join(workspace.path, 'm2_real_to');
    await Directory(from).create(recursive: true);
    await PixivLibrary(to).initialize();
    final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    journal.parent.createSync(recursive: true);
    journal.writeAsStringSync(jsonEncode(<String, dynamic>{
      'from': from,
      'to': to,
      'temporary': '$to.pixiv_pending_x',
      'stage': 'rebased',
      'libraryId': PixivLibrary(to).folder('root').libraryId,
      'snapshot': <String, Object?>{
        'directory': true,
        'files': <String, Object?>{},
        'directories': <String>[],
      },
    }));
    final before = appdata.settings[pixivDownloadDirSettingIndex];

    await MigrationTaskController.instance
        .resumeCheckpoint(kPixivRootMoveTaskKind);

    expect(journal.existsSync(), isFalse);
    expect(appdata.settings[pixivDownloadDirSettingIndex], to,
        reason: 'composition root 的 applySettings 必须写 settings[146]');
    appdata.settings[pixivDownloadDirSettingIndex] = before;
  });

  test('M2 checkpoint：journal 在 capture 后消失 → 不写设置、不建空根', () async {
    final from = p.join(workspace.path, 'm2_from_gone');
    final to = p.join(workspace.path, 'm2_to_gone');
    await Directory(from).create(recursive: true);
    final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    journal.parent.createSync(recursive: true);
    journal.writeAsStringSync(jsonEncode(<String, dynamic>{
      'from': from,
      'to': to,
      'temporary': '$to.pixiv_pending_x',
      'stage': 'copy',
    }));

    var applied = false;
    await PixivRootMoveCheckpoint(
      resumeOverride: () async {
        journal.deleteSync();
      },
      applySettings: (_) async => applied = true,
    ).resume();

    expect(applied, isFalse);
    expect(Directory(to).existsSync(), isFalse);
    expect(File(p.join(to, 'download.db')).existsSync(), isFalse);
  });

  test('M3 live resume：多行 pending 只产生一个任务，进度单调到 1', () async {
    final root = p.join(workspace.path, 'm3_multi');
    appdata.settings[pixivDownloadDirSettingIndex] = root;
    final library = PixivLibrary(root);
    await library.initialize();
    final target = await library.createFolder('target');
    final first = await _seed(library, 'pixiv1', 'a.png');
    final second = await _seed(library, 'pixiv2', 'b.png');
    library.createBatch([first], target.id, move: false);
    library.createBatch([second], target.id, move: false);

    final controller = MigrationTaskController.instance;
    final ids = <String>{};
    final processed = <int>[];
    final fractions = <double?>[];
    void listener() {
      final current = controller.current;
      if (current != null) ids.add(current.id);
      final progress = controller.progress;
      if (progress == null) return;
      processed.add(progress.processedBytes);
      fractions.add(progress.displayFraction);
    }

    controller.addListener(listener);
    addTearDown(() => controller.removeListener(listener));
    await controller.resumeCheckpoint(kPixivBatchMigrationTaskKind);

    expect(ids, hasLength(1), reason: '一个 resume 只能 begin 一次');
    for (var i = 1; i < processed.length; i++) {
      expect(processed[i], greaterThanOrEqualTo(processed[i - 1]));
    }
    final nonNull = fractions.whereType<double>().toList();
    for (var i = 1; i < nonNull.length; i++) {
      expect(nonNull[i], greaterThanOrEqualTo(nonNull[i - 1]));
    }
    expect(controller.isRunning, isFalse);
    expect(controller.progress!.stage, 'done');
    expect(controller.progress!.displayFraction, 1.0);
  });
}

Future<PixivRecord> _seed(
    PixivLibrary library, String id, String name) async {
  await File(p.join(library.root, name)).writeAsString('x');
  final db = PixivLibrary.openDownloads(library.root);
  try {
    db.execute('INSERT INTO download VALUES(?,?,?,?,?,?,?)', [
      id,
      id,
      '',
      0,
      name,
      1.0,
      jsonEncode({'sourceKey': 'pixiv', 'id': id}),
    ]);
  } finally {
    db.dispose();
  }
  return library.find('root', id)!;
}
