/// 088 步骤 6/7：入口 5 的无 UI 库前置 + controller 销账纳入库状态。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/download_media_visibility.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/migration_marker_io.dart';

/// 记录活动库 `init()`/`dispose()` 次数与调用顺序，可注入重开失败。
///
/// 088 第三轮：`dispose()` 必须先于 `init()`（否则 `DownloadManager.init()`
/// 会因 `_dbFilePath` 未清空而快速返回），所以这里同时模拟生产语义：
/// 未 dispose 时 `init()` 直接返回、不换根也不刷新 [activeRows]。
class _FakeDownloadLifecycle implements DownloadManagerLifecycle {
  _FakeDownloadLifecycle(this.path, {this.activeRows});

  @override
  String? path;

  /// 活动库"看得到"的行数。构造时传 1 表示握着已被 seed 改名成 `.bak-*`
  /// 的旧 inode；只有真正 dispose + init 后才会刷新成新库行数。
  int? activeRows;

  int initCount = 0;
  int disposeCount = 0;
  Object? initError;
  Object? disposeError;

  /// 调用顺序，元素为 `dispose` / `init`。
  final List<String> calls = <String>[];

  /// 调用发生**当时**的观察回调（第五轮：用来在 seed 前后记标记）。
  void Function()? onDispose;
  void Function()? onInit;

  /// 模拟活动库是否仍打开；未 dispose 的 `init()` 会快速返回。
  bool _open = true;

  @override
  void dispose() {
    disposeCount++;
    calls.add('dispose');
    onDispose?.call();
    final error = disposeError;
    if (error != null) {
      throw error;
    }
    _open = false;
    activeRows = null;
  }

  @override
  Future<void> init() async {
    initCount++;
    calls.add('init');
    onInit?.call();
    final error = initError;
    if (error != null) {
      throw error;
    }
    // 生产 `DownloadManager.init()` 在 `_dbFilePath` 未清空时直接 return：
    // 不 dispose 就 init 等于什么都没做。
    if (_open) {
      return;
    }
    if (appdata.settings[22].isNotEmpty) {
      path = appdata.settings[22];
    }
    activeRows = await downloadDatabaseRowCount(path ?? '');
    _open = true;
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
  late String previousDownloadRoot;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    previousDownloadRoot = appdata.settings[22];
    await controller.loadPending();
    workspace = await Directory.systemTemp.createTemp('pk088_ctrl_');
  });

  tearDown(() async {
    debugDownloadMigrationRunner = null;
    debugDownloadMigrationWriteDownloadRoot = null;
    downloadManagerLifecycle = null;
    appdata.settings[22] = previousDownloadRoot;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上可能还有句柄，留在临时目录即可。
    }
  });

  Future<void> createDownloadDb(String root, int rows) async {
    await Directory(root).create(recursive: true);
    final db = sqlite3.open(p.join(root, kDownloadDatabaseFileName));
    try {
      // 生产 schema 带 size；`sourceDownloadDatabaseHasRecords` 会同时读
      // count/sum(size)，夹具缺列会被判成 unreadable（不是本用例要测的）。
      db.execute(
          'create table if not exists download (id text primary key, size real);');
      for (var i = 0; i < rows; i++) {
        db.execute("insert into download (id, size) values ('id$i', 1.0);");
      }
    } finally {
      db.dispose();
    }
  }

  DownloadMigrationResult result({
    DownloadDatabaseStatus databaseStatus = DownloadDatabaseStatus.ok,
    List<String> failures = const <String>[],
    List<String> failedNames = const <String>[],
  }) =>
      DownloadMigrationResult(
        movedEntries: 1,
        skippedEntries: 0,
        failures: failures,
        stopped: false,
        failedNames: failedNames,
        databaseStatus: databaseStatus,
      );

  test('入口 5：目标库缺失时 controller.start 先 seed，再交给 runner', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    appdata.settings[22] = to;
    await Directory(from).create(recursive: true);
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    await createDownloadDb(from, 3);

    int? runnerSawTargetRows;
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      runnerSawTargetRows = await downloadDatabaseRowCount(to);
      // 模拟 runner 把源条目搬空（库由迁移外的前置负责）。
      await File(p.join(from, 'comic.jpg')).delete();
      return result();
    };

    await controller.start(from: from, to: to);

    expect(runnerSawTargetRows, 3, reason: 'runner 启动前目标库必须已到位');
    expect(await downloadDatabaseRowCount(to), 3);
    expect(controller.pending, isNull, reason: '目录空 + 库到位 + 无失败 ⇒ 销账');
  });

  test('库未到位时保留 pending，并持久化 databasePending', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    appdata.settings[22] = to;
    await Directory(from).create(recursive: true);
    // 源目录为空（state == empty），但 runner 报告目标库 missing。
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async =>
        result(databaseStatus: DownloadDatabaseStatus.missing);

    await controller.start(from: from, to: to);

    expect(controller.pending, isNotNull, reason: '库没到位不得销账');
    expect(controller.pending!.databasePending, isTrue);
    final restored = await controller.loadPending();
    expect(restored, isNotNull);
    expect(restored!.databasePending, isTrue);
  });

  Future<void> savePending(
    String from,
    String to, {
    List<String> failedEntries = const <String>[],
    bool databasePending = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'download_migration_pending',
      jsonEncode(PendingDownloadMigration(
        from: from,
        to: to,
        failedEntries: failedEntries,
        databasePending: databasePending,
      ).toJson()),
    );
    await controller.loadPending();
  }

  test('源目录不存在 + 目标无库 ⇒ pending 不清（P0-2）', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    appdata.settings[22] = to;
    await savePending(from, to);

    // 不注入 runner：走真实 migrateDownloadEntries 的空源早退分支。
    final startResult = await controller.start(from: from, to: to);

    expect(startResult, isNotNull);
    expect(startResult!.databaseStatus, DownloadDatabaseStatus.missing);
    expect(startResult.databaseSettled, isFalse);
    expect(controller.pending, isNotNull, reason: '源目录不存在不等于迁移完成');
    expect(controller.pending!.databasePending, isTrue);
  });

  test('源库损坏 ⇒ 不判 notApplicable、不启动 runner、pending 不清（P1-1）', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    appdata.settings[22] = to;
    await Directory(from).create(recursive: true);
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    await File(p.join(from, kDownloadDatabaseFileName))
        .writeAsString('not a sqlite db');
    await savePending(from, to);
    var runnerCalls = 0;
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      runnerCalls++;
      return result();
    };

    final startResult = await controller.start(from: from, to: to);

    expect(startResult, isNull);
    expect(runnerCalls, 0, reason: '源库读不了时不得开始搬目录');
    expect(controller.isRunning, isFalse);
    expect(controller.pending, isNotNull, reason: '前置失败必须保留 pending');
  });

  // 088 收官：旧断言是「settings[22] 与 to 不一致 ⇒ controller 先写回再启动」。
  // 用户规则改成「搬完才切」后，controller 的 start **不再**写 settings[22]
  // （那条早写会让配置在内容搬完前指向新根）。切根改由调用方在结果
  // `databaseSettled` 之后执行 —— 这里改为断言"start 完全不碰设置"。
  test('入口 5：settings[22] 与 to 不一致 ⇒ start 不写设置，等搬完再切', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    final stale = p.join(workspace.path, 'stale');
    appdata.settings[22] = stale;
    await Directory(from).create(recursive: true);
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    await savePending(from, to);
    var writeCalls = 0;
    debugDownloadMigrationWriteDownloadRoot = (path) async {
      writeCalls++;
      appdata.settings[22] = path;
    };
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      await File(p.join(from, 'comic.jpg')).delete();
      return result();
    };

    final startResult = await controller.start(from: from, to: to);

    expect(startResult, isNotNull);
    expect(writeCalls, 0, reason: 'start 不得在搬完之前写 settings[22]');
    expect(
      appdata.settings[22].replaceAll('\\', '/'),
      stale.replaceAll('\\', '/'),
      reason: '迁移进行中配置仍指向旧根',
    );
    expect(startResult!.databaseSettled, isTrue, reason: '库就位后调用方才知道可以切根');
    expect(controller.pending, isNull, reason: '目录空 + 库 ok ⇒ 销账');
  });

  test('入口 5：settings 仍指旧根时活动库留在旧根；重开失败保留 pending', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    // settings[22] 为空：活动根只能从 lifecycle.path 得知（旧根）。
    // 088 收官后，settings 既然没被改写，活动库就**不该**被切到 to。
    appdata.settings[22] = '';
    await Directory(from).create(recursive: true);
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    // 源库必须有记录：否则 `sourceHasRecords == false` 时 controller 不做
    // seed（没有记录要保护），第二轮的"seed 后重开失败"就无从触发。
    await createDownloadDb(from, 3);
    await createDownloadDb(to, 3);
    await savePending(from, to);

    final lifecycle = _FakeDownloadLifecycle(from);
    downloadManagerLifecycle = lifecycle;
    var writeCalls = 0;
    debugDownloadMigrationWriteDownloadRoot = (path) async {
      writeCalls++;
      appdata.settings[22] = path;
    };
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      await File(p.join(from, 'comic.jpg')).delete();
      return result();
    };

    final startResult = await controller.start(from: from, to: to);

    expect(startResult, isNotNull);
    expect(writeCalls, 0, reason: '设置由调用方在 databaseSettled 后写');
    // settings[22] 空、目标库本来就有 3 行 ⇒ 不需要 seed，也不需要重开；
    // 活动库继续读旧根，直到调用方真正切根后由 `init()` 换过去。
    expect(lifecycle.initCount, 0, reason: '设置没切就不该把活动库提前换到新根');
    expect(lifecycle.path, from, reason: '活动库必须留在旧根');
    expect(controller.pending, isNull, reason: '目录空 + 库 ok ⇒ 销账');

    // 第二轮：目标库落后（0 行）⇒ 必须 seed；settings 已等于 to 时，
    // seed 换掉 inode 后仍要 dispose → init 把活动库重开到新库。
    // `createDownloadDb` 是"建表 + 追加行"，要先删掉第一轮留下的 3 行库，
    // 否则目标仍 >= 源，不会触发 seed。
    appdata.settings[22] = to;
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    await File(p.join(to, kDownloadDatabaseFileName)).delete();
    await createDownloadDb(to, 0);
    await savePending(from, to, databasePending: true);
    lifecycle.path = to;
    lifecycle.initError = StateError('db locked');

    final failedResult = await controller.start(from: from, to: to);

    expect(failedResult, isNull, reason: '重开失败必须中止并保留 pending');
    expect(lifecycle.initCount, 1, reason: 'seed 之后必须尝试重开一次');
    expect(controller.isRunning, isFalse);
    expect(controller.pending, isNotNull, reason: '重开失败不得销账');
    expect(controller.pending!.databasePending, isTrue);
    final restored = await controller.loadPending();
    expect(restored, isNotNull);
    expect(restored!.databasePending, isTrue);
  });

  test('入口 5：settings 已一致但 seed 替换了目标库 ⇒ 先 dispose 再 init（第三轮）', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    // 关键：settings[22] **已经等于 to**，`rootRewritten` 会是 false；
    // 但目标库落后（1 行），prelude 仍会 seed 并把它改名成 `.bak-*`。
    appdata.settings[22] = to;
    await Directory(from).create(recursive: true);
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    await createDownloadDb(from, 3);
    await createDownloadDb(to, 1);
    await savePending(from, to);

    // 活动库"握着旧 inode"：未 dispose 时 init 快速返回，只能看到 1 行。
    final lifecycle = _FakeDownloadLifecycle(to, activeRows: 1);
    downloadManagerLifecycle = lifecycle;
    var writeCalls = 0;
    debugDownloadMigrationWriteDownloadRoot = (path) async {
      writeCalls++;
      appdata.settings[22] = path;
    };
    int? runnerSawTargetRows;
    int? runnerSawActiveRows;
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      runnerSawTargetRows = await downloadDatabaseRowCount(to);
      // 活动库（UI 读的那个句柄）在 runner 启动时看到的本数。
      runnerSawActiveRows = lifecycle.activeRows;
      await File(p.join(from, 'comic.jpg')).delete();
      return result();
    };

    final startResult = await controller.start(from: from, to: to);

    expect(startResult, isNotNull);
    expect(writeCalls, 0, reason: 'settings[22] 本来就等于 to，不该写回');
    // seed 的判据：旧库确实被改名留档（活动库握着的就是它）。
    final backups = Directory(to)
        .listSync()
        .whereType<File>()
        .where((f) =>
            p.basename(f.path).startsWith('$kDownloadDatabaseFileName.bak-'))
        .toList();
    expect(backups, hasLength(1), reason: '旧库必须先改名成 .bak-* 再被覆盖');
    // 第五轮后：seed 之前先关一次（rename 需要没有打开的句柄），seed 之后
    // 仍保留第四轮的 dispose → init 强制重开，所以是两次 dispose。
    expect(lifecycle.disposeCount, 2, reason: 'seed 前关一次 + seed 后重开前再关一次');
    expect(lifecycle.initCount, 1, reason: 'dispose 后必须重开活动库');
    expect(lifecycle.calls, ['dispose', 'dispose', 'init'],
        reason: '顺序必须是 seed 前 dispose、seed 后 dispose → init');
    expect(runnerSawTargetRows, 3, reason: 'runner 启动前目标库必须已到位');
    expect(runnerSawActiveRows, 3, reason: '活动库必须重开到新库，不是旧 inode 的 1 行');
    expect(controller.pending, isNull, reason: '目录空 + 库 ok ⇒ 销账');
  });

  test('入口 5：settings 已一致、目标库不落后，但活动库仍指旧根 ⇒ dispose→init（第四轮漏口 2）', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    // 漏口 2 的精确条件：settings[22] == to；目标库已和源库同量（本次不 seed）；
    // 但活动库还握着旧根 —— `rootRewritten` / `seeded` 都为 false。
    appdata.settings[22] = to;
    await Directory(from).create(recursive: true);
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    await createDownloadDb(from, 3);
    await createDownloadDb(to, 3);
    await savePending(from, to);

    final lifecycle = _FakeDownloadLifecycle(from, activeRows: 0);
    downloadManagerLifecycle = lifecycle;
    var writeCalls = 0;
    debugDownloadMigrationWriteDownloadRoot = (path) async {
      writeCalls++;
      appdata.settings[22] = path;
    };
    int? runnerSawTargetRows;
    int? runnerSawActiveRows;
    String? runnerSawLifecyclePath;
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      runnerSawTargetRows = await downloadDatabaseRowCount(to);
      runnerSawActiveRows = lifecycle.activeRows;
      runnerSawLifecyclePath = lifecycle.path;
      await File(p.join(from, 'comic.jpg')).delete();
      return result();
    };

    final startResult = await controller.start(from: from, to: to);

    expect(startResult, isNotNull);
    expect(writeCalls, 0, reason: 'settings[22] 本来就等于 to，不该写回');
    expect(lifecycle.disposeCount, 1, reason: '活动库根不一致必须关掉旧句柄');
    expect(lifecycle.initCount, 1, reason: 'dispose 后必须重开活动库');
    expect(lifecycle.calls, ['dispose', 'init'],
        reason: '顺序必须是 dispose → init');
    expect(
      runnerSawTargetRows,
      3,
      reason: '未 seed 时目标库也必须在 runner 启动前就位',
    );
    expect(
      runnerSawLifecyclePath?.replaceAll('\\', '/'),
      to.replaceAll('\\', '/'),
      reason: 'runner 看到的活动库根必须是 to',
    );
    expect(
      runnerSawActiveRows,
      3,
      reason: '活动库必须真的重开到 to 的库，而不是旧根句柄',
    );
    expect(controller.pending, isNull, reason: '目录空 + 库 ok ⇒ 销账');
  });

  test('入口 5：settings 与 lifecycle.path 都已指向 to ⇒ 不无谓重开（第四轮）', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    appdata.settings[22] = to;
    await Directory(from).create(recursive: true);
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    await createDownloadDb(from, 3);
    await createDownloadDb(to, 3);
    await savePending(from, to);

    final lifecycle = _FakeDownloadLifecycle(to, activeRows: 3);
    downloadManagerLifecycle = lifecycle;
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      await File(p.join(from, 'comic.jpg')).delete();
      return result();
    };

    final startResult = await controller.start(from: from, to: to);

    expect(startResult, isNotNull);
    expect(lifecycle.disposeCount, 0, reason: '已就位时不该无谓关库');
    expect(lifecycle.initCount, 0, reason: '已就位时不该无谓重开');
    expect(controller.pending, isNull);
  });

  test(
      '入口 5：settings==to、lifecycle.path==to、目标库落后 ⇒ seed 前先 dispose，seed 后仍 dispose→init（第五轮）',
      () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    // 触发 seed 的三个条件同时成立：settings[22] == to、活动库根 == to、
    // 目标库（1 行）落后于源库（3 行）。seed 会把 to/download.db 改名成
    // `.bak-*`，所以活动库必须在 seed **之前**就关掉。
    appdata.settings[22] = to;
    await Directory(from).create(recursive: true);
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    await createDownloadDb(from, 3);
    await createDownloadDb(to, 1);
    await savePending(from, to);

    final lifecycle = _FakeDownloadLifecycle(to, activeRows: 1);
    downloadManagerLifecycle = lifecycle;

    // 标记：每次 dispose 时目标根里已有几份 `.bak-*`。
    // 0 = seed 还没 rename（说明 dispose 在 seed 之前）；1 = seed 已完成。
    final disposeSawBackups = <int>[];
    lifecycle.onDispose = () {
      disposeSawBackups.add(Directory(to)
          .listSync()
          .whereType<File>()
          .where((f) =>
              p.basename(f.path).startsWith('$kDownloadDatabaseFileName.bak-'))
          .length);
    };
    final initOrder = <String>[];
    lifecycle.onInit = () => initOrder.add('init');

    int? runnerSawTargetRows;
    int? runnerSawActiveRows;
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      runnerSawTargetRows = await downloadDatabaseRowCount(to);
      runnerSawActiveRows = lifecycle.activeRows;
      await File(p.join(from, 'comic.jpg')).delete();
      return result();
    };

    final startResult = await controller.start(from: from, to: to);

    expect(startResult, isNotNull);
    expect(
      disposeSawBackups,
      [0, 1],
      reason: '第一次 dispose 必须在 seed rename 之前（备份数 0），'
          '第二次是 seed 之后的强制重开（备份数 1）',
    );
    expect(
      lifecycle.calls,
      ['dispose', 'dispose', 'init'],
      reason: 'seed 前关一次；seed 后仍保留第四轮的 dispose → init',
    );
    expect(initOrder, ['init']);
    expect(runnerSawTargetRows, 3, reason: 'runner 启动前目标库必须已到位');
    expect(runnerSawActiveRows, 3, reason: '活动库必须重开到新库');
    expect(controller.pending, isNull);
  });

  test('入口 5：seed 抛异常 ⇒ 活动库重新 init、settings 未切换、pending 保留（第五轮）', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    final stale = p.join(workspace.path, 'stale');
    // settings[22] 故意停在第三个根：任何"切换设置"都会改变这个值，便于断言未切换。
    appdata.settings[22] = stale;
    await Directory(from).create(recursive: true);
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    await createDownloadDb(from, 3);
    // 让 seed 在复制阶段抛异常：目标根里 download.db 是**目录**，
    // `sourceDb.copy()` 必然失败（rename 前的目标库探测按 missing 处理）。
    await Directory(p.join(to, kDownloadDatabaseFileName))
        .create(recursive: true);
    await savePending(from, to, databasePending: true);

    final lifecycle = _FakeDownloadLifecycle(to, activeRows: 1);
    downloadManagerLifecycle = lifecycle;
    var runnerCalls = 0;
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      runnerCalls++;
      return result();
    };

    final startResult = await controller.start(from: from, to: to);

    expect(startResult, isNull);
    expect(lifecycle.calls, ['dispose', 'init'],
        reason: 'seed 前关库，seed 失败后必须把库开回来');
    expect(
      appdata.settings[22].replaceAll('\\', '/'),
      stale.replaceAll('\\', '/'),
      reason: '前置失败不得切换下载目录设置',
    );
    expect(runnerCalls, 0);
    expect(controller.isRunning, isFalse);
    expect(controller.pending, isNotNull, reason: 'seed 失败不得销账');
    expect(controller.pending!.databasePending, isTrue);
  });

  test('入口 5：仅 lifecycle.path 不一致触发重开时，dispose 失败仍保留 pending（第四轮）', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    appdata.settings[22] = to;
    await Directory(from).create(recursive: true);
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    await createDownloadDb(from, 3);
    await createDownloadDb(to, 3);
    await savePending(from, to, databasePending: true);

    final lifecycle = _FakeDownloadLifecycle(from, activeRows: 0)
      ..disposeError = StateError('dispose failed');
    downloadManagerLifecycle = lifecycle;
    var runnerCalls = 0;
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      runnerCalls++;
      return result();
    };

    final startResult = await controller.start(from: from, to: to);

    expect(startResult, isNull);
    expect(lifecycle.disposeCount, 1);
    expect(lifecycle.initCount, 0, reason: 'dispose 失败不得继续 init');
    expect(runnerCalls, 0);
    expect(controller.isRunning, isFalse);
    expect(controller.pending, isNotNull, reason: '重开失败不得销账');
    expect(controller.pending!.databasePending, isTrue);
  });

  test('入口 5：dispose/init 抛异常 ⇒ 返回 null、保留 pending（第三轮）', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    appdata.settings[22] = to;
    await Directory(from).create(recursive: true);
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    await createDownloadDb(from, 3);
    await createDownloadDb(to, 1);
    await savePending(from, to, databasePending: true);

    final lifecycle = _FakeDownloadLifecycle(to, activeRows: 1);
    downloadManagerLifecycle = lifecycle;
    var runnerCalls = 0;
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      runnerCalls++;
      return result();
    };

    // 第一轮：dispose 抛异常。
    lifecycle.disposeError = StateError('dispose failed');
    final disposeFailed = await controller.start(from: from, to: to);

    expect(disposeFailed, isNull);
    expect(lifecycle.disposeCount, 1);
    expect(lifecycle.initCount, 0, reason: 'dispose 失败不得继续 init');
    expect(runnerCalls, 0);
    expect(controller.isRunning, isFalse);
    expect(controller.pending, isNotNull, reason: '重开失败不得销账');
    expect(controller.pending!.databasePending, isTrue);
    expect((await controller.loadPending())!.databasePending, isTrue);

    // 第二轮：init 抛异常。先把目标库改回落后的 1 行，保证再次 seed。
    lifecycle.disposeError = null;
    lifecycle.initError = StateError('db locked');
    await File(p.join(to, kDownloadDatabaseFileName)).delete();
    await createDownloadDb(to, 1);
    await savePending(from, to, databasePending: true);

    final initFailed = await controller.start(from: from, to: to);

    expect(initFailed, isNull);
    // 第五轮后：每轮 seed 前各关一次（1 + 1），第二轮 seed 成功后重开前再关一次
    // （+1）⇒ 3。第一轮 dispose 在 seed 之前就抛异常，只记 1 次。
    expect(lifecycle.disposeCount, 3,
        reason: '_preparing 必须复位，第二次仍能进前置；seed 前后各一次 dispose');
    expect(lifecycle.initCount, 1);
    expect(runnerCalls, 0);
    expect(controller.isRunning, isFalse);
    expect(controller.pending, isNotNull, reason: '重开失败不得销账');
    expect(controller.pending!.databasePending, isTrue);
  });

  // 088 收官：旧用例断言「settings 写回失败 ⇒ start 返回 null 并保留 pending」。
  // start 已不再写设置，写失败只可能发生在搬完之后由调用方切根时，所以这里
  // 反转为：设置通道抛异常也不得影响本轮迁移（内容照搬、库照 seed、正常销账）。
  test('入口 5：设置写入通道异常不影响本轮迁移（切根推迟到搬完）', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    final stale = p.join(workspace.path, 'stale');
    appdata.settings[22] = stale;
    await Directory(from).create(recursive: true);
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    await savePending(from, to);
    var writeCalls = 0;
    debugDownloadMigrationWriteDownloadRoot = (_) async {
      writeCalls++;
      throw StateError('prefs full');
    };
    var runnerCalls = 0;
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      runnerCalls++;
      await File(p.join(from, 'comic.jpg')).delete();
      return result();
    };

    final startResult = await controller.start(from: from, to: to);

    expect(startResult, isNotNull, reason: '设置写入不参与本轮迁移的成败');
    expect(runnerCalls, 1);
    expect(writeCalls, 0, reason: 'start 不该尝试写设置');
    expect(
      appdata.settings[22].replaceAll('\\', '/'),
      stale.replaceAll('\\', '/'),
      reason: '迁移期间配置保持原值',
    );
    expect(controller.pending, isNull, reason: '目录空 + 库 ok ⇒ 销账');
  });

  test('旧 pending 的 download.db 不进入 retryEntries（P2-2）', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    appdata.settings[22] = to;
    await Directory(from).create(recursive: true);
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    await savePending(from, to,
        failedEntries: <String>['B', kDownloadDatabaseFileName]);
    Set<String>? seenRetry;
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      seenRetry = retryEntries;
      return result(failedNames: const <String>['B']);
    };

    await controller.start(from: from, to: to);

    expect(seenRetry, {'B'});
    expect(controller.pending!.failedEntries, ['B']);
  });

  test('migration_task：前置失败不报"正在运行"（P1-3 文案）', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    appdata.settings[22] = to;
    await Directory(from).create(recursive: true);
    await File(p.join(from, kDownloadDatabaseFileName))
        .writeAsString('not a sqlite db');
    await savePending(from, to);

    Object? failure;
    try {
      await DownloadMigrationCheckpoint().resume();
    } catch (e) {
      failure = e;
    }

    expect(failure, isA<StateError>());
    expect((failure! as StateError).message, contains('前置检查未通过'));
    expect((failure as StateError).message, isNot(contains('正在运行')));
    expect(controller.isRunning, isFalse);
  });

  // 088 收官：任务面板续跑拿不到 BuildContext，切根只能走设置写入 seam。
  // 断言的是"搬完 + 库到位之后才写"，这是新顺序在无 UI 入口上的落点。
  test('migration_task：搬完且库到位 ⇒ resume 写 settings[22]=to', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    appdata.settings[22] = from;
    await Directory(from).create(recursive: true);
    await File(p.join(from, 'comic.jpg')).writeAsString('X');
    await createDownloadDb(from, 3);
    await savePending(from, to);
    final writes = <String>[];
    debugDownloadMigrationWriteDownloadRoot = (path) async {
      writes.add(path);
      appdata.settings[22] = path;
    };
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      await File(p.join(from, 'comic.jpg')).delete();
      return result();
    };

    await DownloadMigrationCheckpoint().resume();

    expect(writes.map((path) => path.replaceAll('\\', '/')).toList(),
        [to.replaceAll('\\', '/')],
        reason: '续跑入口在结果 settled 之后写一次设置');
    expect(
      appdata.settings[22].replaceAll('\\', '/'),
      to.replaceAll('\\', '/'),
    );
    expect(controller.pending, isNull, reason: '搬运完成即销账');
  });

  test('migration_task：库没到位 ⇒ resume 不写 settings[22]', () async {
    final from = p.join(workspace.path, 'old');
    final to = p.join(workspace.path, 'new');
    appdata.settings[22] = from;
    await Directory(from).create(recursive: true);
    await savePending(from, to);
    var writeCalls = 0;
    debugDownloadMigrationWriteDownloadRoot = (path) async {
      writeCalls++;
      appdata.settings[22] = path;
    };
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async =>
        result(databaseStatus: DownloadDatabaseStatus.behind);

    await DownloadMigrationCheckpoint().resume();

    expect(writeCalls, 0, reason: '库没到位不得切根');
    expect(
      appdata.settings[22].replaceAll('\\', '/'),
      from.replaceAll('\\', '/'),
      reason: '配置保持原值',
    );
  });

  group('落相册可见性前后的目标库硬断言（088 收官修复）', () {
    late Directory mediaWorkspace;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    setUp(() async {
      mediaWorkspace = await Directory.systemTemp.createTemp('pk088_media_');
      debugResetDownloadMediaVisibility();
      debugResetMediaGateProbe();
    });

    tearDown(() async {
      messenger.setMockMethodCallHandler(kMigrationMediaChannel, null);
      debugResetDownloadMediaVisibility();
      debugResetMediaGateProbe();
      try {
        await mediaWorkspace.delete(recursive: true);
      } catch (_) {
        // Windows 上可能还有句柄，留在临时目录即可。
      }
    });

    Future<String> seedTargetWithDb(int rows) async {
      final root = p.join(mediaWorkspace.path, 'new');
      await Directory(root).create(recursive: true);
      await createDownloadDb(root, rows);
      return root;
    }

    test('纯函数：before 为 null 不判丢库，after 变 null 或变少才算丢', () {
      expect(lostTargetDatabase(beforeRows: null, afterRows: null), isFalse);
      expect(lostTargetDatabase(beforeRows: null, afterRows: 3), isFalse);
      expect(lostTargetDatabase(beforeRows: 5, afterRows: null), isTrue);
      expect(lostTargetDatabase(beforeRows: 5, afterRows: 0), isTrue);
      expect(lostTargetDatabase(beforeRows: 5, afterRows: 5), isFalse);
      expect(lostTargetDatabase(beforeRows: 5, afterRows: 6), isFalse,
          reason: '行数变多不是这条路径的破坏形态，不能误判中止');
    });

    test('写入迁移隔离标记期间目标库消失 ⇒ 不跑 runner、保留 pending、诊断留证', () async {
      // 复制前始终 hideRoot；直接在目标 .nomedia 写入期间模拟外部删除库。
      SharedPreferences.setMockInitialValues(<String, Object>{
        kDownloadRootMediaVisiblePrefsKey: true,
      });
      debugResetDownloadMediaVisibility();

      final from = p.join(mediaWorkspace.path, 'old');
      await Directory(from).create(recursive: true);
      await File(p.join(from, 'comic.jpg')).writeAsString('X');
      await createDownloadDb(from, 3);
      final to = await seedTargetWithDb(3);
      appdata.settings[22] = to;
      await File(p.join(to, 'cover.jpg')).writeAsString('IMG');

      var runnerRan = false;
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async {
        runnerRan = true;
        return result();
      };

      var markerWrites = 0;
      final migrated = await runWithMigrationMarkerWrite(
        root: to,
        body: () => controller.start(from: from, to: to),
        afterWrite: () async {
          markerWrites++;
          await File(p.join(to, kDownloadDatabaseFileName)).delete();
        },
      );

      expect(markerWrites, 1, reason: '必须在真实标记写入期间触发故障');
      expect(migrated, isNull, reason: '库在写入隔离标记期间丢了必须硬中止');
      expect(runnerRan, isFalse, reason: '中止时不跑 runner');
      expect(downloadMediaGateProbe.blocked, isTrue);
      expect(downloadMediaGateProbe.beforeRows, 3);
      expect(downloadMediaGateProbe.afterRows, isNull);
      expect(controller.pending, isNotNull, reason: '中止不得销账');
      expect(controller.isRunning, isFalse, reason: '中止后必须回到可重试状态');
      expect(File(p.join(from, 'comic.jpg')).existsSync(), isTrue,
          reason: '源内容一个字节都不能动');
    });

    test('中止日志里的根用两段标签：同名不同父可区分（日志盲点回归）', () async {
      // 事故日志是 `fromRoot=p toRoot=test2`，而真实的两个根可能都叫 `p`。
      // 只测 `downloadRootLogLabel` 纯函数不够：`_logRootLabel` 一旦被改回
      // basename，这里的中止日志会退化成 "fromRoot=p toRoot=p"，排查时仍然
      // 判不出方向。所以这条用例必须走真日志。
      SharedPreferences.setMockInitialValues(<String, Object>{
        kDownloadRootMediaVisiblePrefsKey: true,
      });
      debugResetDownloadMediaVisibility();

      // 两个根的最后一段同名（p），靠父目录区分。
      final from = p.join(mediaWorkspace.path, 'test', 'p');
      final to = p.join(mediaWorkspace.path, '_migtest', 'p');
      await Directory(from).create(recursive: true);
      await File(p.join(from, 'comic.jpg')).writeAsString('X');
      await createDownloadDb(from, 3);
      await Directory(to).create(recursive: true);
      await createDownloadDb(to, 3);
      await File(p.join(to, 'cover.jpg')).writeAsString('IMG');
      appdata.settings[22] = to;

      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async =>
          result();

      LogManager.clear();
      var markerWrites = 0;
      final migrated = await runWithMigrationMarkerWrite(
        root: to,
        body: () => controller.start(from: from, to: to),
        afterWrite: () async {
          markerWrites++;
          await File(p.join(to, kDownloadDatabaseFileName)).delete();
        },
      );

      expect(markerWrites, 1, reason: '必须在真实标记写入期间触发故障');
      expect(migrated, isNull, reason: '前置中止的用例前提');
      final abortLine = LogManager.logs
          .map((log) => log.content)
          .where((content) => content.contains('落相册可见性后目标库丢失'))
          .toList();
      expect(abortLine, hasLength(1), reason: '中止必须留日志');
      expect(abortLine.single, contains('fromRoot=test/p'),
          reason: '父目录必须进标签，否则同名根判不出方向');
      expect(abortLine.single, contains('toRoot=_migtest/p'));
      expect(abortLine.single, isNot(contains('fromRoot=p ')),
          reason: '只剩 basename 等于事故日志里的盲点，回归了');
      expect(abortLine.single, isNot(contains('toRoot=p ')));
    });

    test('允许相册可见时复制前仍有隔离标记，媒体扫描只在 runner 完成后执行', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kDownloadRootMediaVisiblePrefsKey: true,
      });
      debugResetDownloadMediaVisibility();
      final from = p.join(mediaWorkspace.path, 'old');
      await createDownloadDb(from, 3);
      await File(p.join(from, 'comic.jpg')).writeAsString('X');
      final to = await seedTargetWithDb(3);
      await File(p.join(to, 'cover.jpg')).writeAsString('IMG');
      appdata.settings[22] = to;

      final events = <String>[];
      var runnerFinished = false;
      var scans = 0;
      messenger.setMockMethodCallHandler(kMigrationMediaChannel, (call) async {
        if (call.method == 'scanFiles') {
          scans++;
          events.add('scanFiles');
          expect(runnerFinished, isTrue, reason: '不能在复制之前或复制期间主动请求媒体扫描');
          expect(await File(p.join(to, kNoMediaFileName)).exists(), isFalse,
              reason: '只有复制结束后才按可见开关撤掉隔离标记');
          final paths = (call.arguments as Map)['paths'] as List;
          expect(paths, contains(p.join(to, 'comic.jpg')));
          return paths.length;
        }
        return 0;
      });
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async {
        events.add('runner-start');
        expect(DownloadMediaVisibility.instance.visible, isTrue,
            reason: '必须验证真实开启相册可见的分支');
        expect(scans, 0, reason: 'runner 启动前没有 scanFiles');
        expect(await File(p.join(to, kNoMediaFileName)).exists(), isTrue,
            reason: '可见开关开启也必须先完成迁移隔离');
        final source = File(p.join(from, 'comic.jpg'));
        await source.copy(p.join(to, 'comic.jpg'));
        await source.delete();
        expect(scans, 0, reason: '复制期间不扫描媒体文件');
        runnerFinished = true;
        events.add('runner-finished');
        return result();
      };

      final migrated = await controller.start(from: from, to: to);

      expect(migrated, isNotNull);
      expect(migrated!.failures, isEmpty);
      expect(downloadMediaGateProbe.blocked, isFalse);
      expect(controller.pending, isNull);
      expect(scans, 1);
      expect(events, ['runner-start', 'runner-finished', 'scanFiles']);
      expect(await File(p.join(to, kNoMediaFileName)).exists(), isFalse);
    });

    test('目标本来就没有库 ⇒ 不判丢库，正常跑 runner', () async {
      final from = p.join(mediaWorkspace.path, 'old');
      await Directory(from).create(recursive: true);
      final to = p.join(mediaWorkspace.path, 'new');
      appdata.settings[22] = to;
      var runnerRan = false;
      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async {
        runnerRan = true;
        return result();
      };

      await controller.start(from: from, to: to);

      expect(runnerRan, isTrue);
      expect(downloadMediaGateProbe.blocked, isFalse);
      expect(downloadMediaGateProbe.beforeRows, isNull);
    });
  });
}
