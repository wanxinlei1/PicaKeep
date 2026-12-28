/// 079 P0-6：APP →「存储位置」分区顶部挂 `MigrationTaskPanel`。
///
/// ## 为什么要挂载真实 `SettingsPage` 而不是直接调 `buildAppSettings`
///
/// `_DownloadDirTile` / `PixivDownloadDirTile` 会读 `App.dataPath`（`late`），
/// 不初始化 App 直接渲染会抛 `LateInitializationError`；而且 `buildAppSettings`
/// 内部会 `Navigator.of(context)`，传一个假 context 会炸。
/// 所以照 `settings_section_divider_test.dart` 的现成挂法：mock
/// `PathProviderPlatform` + `App.init(dataPathOverride: ...)`。
library;

import 'dart:ffi' hide Size;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/migration_task_panel.dart';
import 'package:picakeep/components/progress_bar.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final Directory root;

  Future<String> _dir(String name) async =>
      (await Directory(p.join(root.path, name)).create(recursive: true)).path;

  @override
  Future<String?> getApplicationCachePath() => _dir('cache');

  @override
  Future<String?> getApplicationSupportPath() => _dir('support');
}

/// 记录活动库重开次数与顺序；未 dispose 时 init 快速返回，模拟生产语义。
class _FakeDownloadLifecycle implements DownloadManagerLifecycle {
  _FakeDownloadLifecycle(this.path, {this.activeRows});

  @override
  String? path;

  int? activeRows;
  int initCount = 0;
  int disposeCount = 0;
  final List<String> calls = <String>[];
  bool _open = true;

  /// 第五轮：dispose 发生**当时**的观察回调（用来判断它是否在 seed 之前）。
  void Function()? onDispose;

  @override
  void dispose() {
    disposeCount++;
    calls.add('dispose');
    onDispose?.call();
    _open = false;
    activeRows = null;
  }

  @override
  Future<void> init() async {
    initCount++;
    calls.add('init');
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

Future<void> _createDownloadDb(String root, int rows) async {
  await Directory(root).create(recursive: true);
  final db = sqlite3.open(p.join(root, kDownloadDatabaseFileName));
  try {
    db.execute(
        'create table if not exists download (id text primary key, size real);');
    for (var i = 0; i < rows; i++) {
      db.execute("insert into download (id, size) values ('id$i', 1.0);");
    }
  } finally {
    db.dispose();
  }
}

Future<PackageInfo> _packageInfo() async => PackageInfo(
      appName: 'PicaKeep',
      packageName: 'shiki.picakeep',
      version: 'test',
      buildNumber: '0',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll')),
    );
  }

  late Directory workspace;
  late PathProviderPlatform savedPaths;
  late List<String> savedSettings;
  late DownloadManagerLifecycle? savedLifecycle;
  final controller = MigrationTaskController.instance;

  setUpAll(() async {
    savedPaths = PathProviderPlatform.instance;
    savedSettings = List.of(appdata.settings);
    savedLifecycle = downloadManagerLifecycle;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    workspace =
        await Directory.systemTemp.createTemp('picakeep_app_migration_');
    PathProviderPlatform.instance = _Paths(workspace);
    await App.init(dataPathOverride: p.join(workspace.path, 'data'));
  });

  tearDownAll(() async {
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    downloadManagerLifecycle = savedLifecycle;
    PathProviderPlatform.instance = savedPaths;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {}
  });

  tearDown(() {
    final current = controller.current;
    if (current != null) controller.finish(current.id);
    appdata.settings[22] = savedSettings[22];
    downloadManagerLifecycle = savedLifecycle;
  });

  Widget page() => const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(size: Size(400, 900)),
          child: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 400,
                child: SettingsPage(
                  initialPage: 4,
                  packageInfoLoader: _packageInfo,
                ),
              ),
            ),
          ),
        ),
      );

  testWidgets('「存储位置」标题下方有 MigrationTaskPanel（无任务时高度为 0）', (tester) async {
    await tester.pumpWidget(page());
    await tester.pump();

    expect(find.text('存储位置'), findsOneWidget);
    expect(find.byType(MigrationTaskPanel), findsOneWidget);
    // 面板在标题**下方**（不是上方）。用 `greaterThan`：`>=` 在"dy 恰好相等"
    // （面板被插到标题之前/与标题同基线）时也会通过，等于没断言。
    expect(
      tester.getTopLeft(find.byType(MigrationTaskPanel)).dy,
      greaterThan(tester.getTopLeft(find.text('存储位置')).dy),
    );
    // 无任务且无未完成迁移 → SizedBox.shrink()，不占高度。
    expect(find.byType(PkProgressBar), findsNothing);
    expect(find.text('查看'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('M4 任务上报后出现进度条与「查看」；finish 后收起', (tester) async {
    await tester.pumpWidget(page());
    await tester.pump();

    final handle = controller.begin(
      kind: kDownloadMigrationTaskKind,
      total: 4,
    );
    handle.report(
      stage: 'copying',
      completed: 1,
      total: 4,
      currentEntry: 'A',
      processedBytes: 10,
      totalBytes: 40,
    );
    await tester.pump();

    expect(find.byType(PkProgressBar), findsOneWidget);
    expect(find.text('查看'), findsOneWidget);
    expect(find.text('下载目录迁移'), findsOneWidget);
    expect(find.text('1 / 4'), findsNothing); // 122：不再显示条目计数
    // 133：M4 面板与对话框同源 —— 两行是「剩余文件 / 速度」，不是「已处理 / 总量」。
    expect(find.textContaining('剩余文件: 3'), findsOneWidget);
    expect(find.textContaining('速度:'), findsOneWidget);
    expect(find.text('10 B / 40 B'), findsNothing);
    expect(
      tester.widget<PkProgressBar>(find.byType(PkProgressBar)).value,
      isNotNull,
    );

    handle.report(
      stage: 'copying',
      completed: 3,
      total: 4,
      currentEntry: 'B',
      processedBytes: 30,
      totalBytes: 40,
    );
    await tester.pump();
    final value =
        tester.widget<PkProgressBar>(find.byType(PkProgressBar)).value!;
    // 这里直接给壳上报（不经 M4 adapter），所以 `displayFraction` 走
    // `unit == items` 的 `fraction` = 3/4；0.9/0.1 加权只在
    // `DownloadMigrationProgress.fraction` 里（由 adapter 映射成 overallFraction）。
    expect(value, closeTo(0.75, 1e-9));

    handle.finish();
    await tester.pump();
    expect(find.byType(PkProgressBar), findsNothing);
    // 面板本身仍在树里，只是返回 SizedBox.shrink()。
    expect(find.byType(MigrationTaskPanel), findsOneWidget);
  });

  testWidgets('迁移前置：settings 已等于 to 但目标库落后 ⇒ seed 后强制 dispose→init（第四轮漏口 1）',
      (tester) async {
    final from = p.join(workspace.path, 'leak1_old');
    final to = p.join(workspace.path, 'leak1_new');
    final lifecycle = _FakeDownloadLifecycle(to, activeRows: 1);
    downloadManagerLifecycle = lifecycle;
    BuildContext? capturedContext;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            capturedContext = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    // testWidgets 默认跑在 fake async 里，真实文件/SQLite IO 必须放进
    // runAsync，否则 Directory.create 的 Future 永远不会完成。
    var prepared = false;
    int? targetRows;
    var backups = const <File>[];
    // 第五轮：记录每次 dispose 时目标根里已有几份 `.bak-*`。
    // 0 = seed 还没 rename（dispose 在 seed 之前）；1 = seed 已完成。
    final disposeSawBackups = <int>[];
    lifecycle.onDispose = () {
      disposeSawBackups.add(Directory(to)
          .listSync()
          .whereType<File>()
          .where((file) => p
              .basename(file.path)
              .startsWith('$kDownloadDatabaseFileName.bak-'))
          .length);
    };
    await tester.runAsync(() async {
      await Directory(from).create(recursive: true);
      await File(p.join(from, 'comic.jpg')).writeAsString('X');
      await _createDownloadDb(from, 3);
      await _createDownloadDb(to, 1);
      // 漏口 1：settings[22] 已经等于 to，_activateDownloadRoot 里的普通 init()
      // 会命中 DownloadManager 的快速返回；seed 换掉 to/download.db 后仍读旧 inode。
      appdata.settings[22] = to;

      prepared = await debugPrepareDownloadMigrationForTest(
        capturedContext!,
        from: from,
        to: to,
      );
      targetRows = await downloadDatabaseRowCount(to);
      backups = Directory(to)
          .listSync()
          .whereType<File>()
          .where((file) => p
              .basename(file.path)
              .startsWith('$kDownloadDatabaseFileName.bak-'))
          .toList();
    });

    expect(prepared, isTrue);
    expect(
        appdata.settings[22].replaceAll('\\', '/'), to.replaceAll('\\', '/'));
    // 第五轮：seed 会把 to/download.db 改名成 .bak-*，所以必须在 seed **之前**
    // 先关一次；seed 之后仍保留第四轮的 dispose → init 强制重开。
    expect(disposeSawBackups, [0, 1],
        reason: '第一次 dispose 必须在 seed rename 之前（备份数 0），'
            '第二次是 seed 之后的强制重开（备份数 1）');
    expect(lifecycle.disposeCount, 2,
        reason: 'seed 前关一次 + seed 后重开前再关一次');
    expect(lifecycle.initCount, 1, reason: 'dispose 后必须重开活动库');
    expect(lifecycle.calls, ['dispose', 'dispose', 'init'],
        reason: '顺序必须是 seed 前 dispose、seed 后 dispose → init');
    expect(lifecycle.path?.replaceAll('\\', '/'), to.replaceAll('\\', '/'));
    expect(lifecycle.activeRows, 3, reason: '活动库必须真的重开到新库，而不是旧 inode 的 1 行');
    expect(targetRows, 3);
    expect(backups, hasLength(1), reason: '旧目标库应被 seed 改名留档');
  });

  testWidgets('迁移前置：seed 抛异常 ⇒ 活动库重新 init、settings 未切换（第五轮）',
      (tester) async {
    final from = p.join(workspace.path, 'prelude_fail_old');
    final to = p.join(workspace.path, 'prelude_fail_new');
    final stale = p.join(workspace.path, 'prelude_fail_stale');
    final lifecycle = _FakeDownloadLifecycle(to, activeRows: 1);
    downloadManagerLifecycle = lifecycle;
    BuildContext? capturedContext;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            capturedContext = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    // 失败路径会 `showDialog` 并等用户点「知道了」；测试里没有可点的人。
    // 先把这个 Builder 换掉，让 capturedContext 变成 unmounted —— 生产语义
    // 是「页面已经不在就别弹窗」，正好让失败路径不阻塞地走完。
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));

    var prepared = true;
    await tester.runAsync(() async {
      await Directory(from).create(recursive: true);
      await File(p.join(from, 'comic.jpg')).writeAsString('X');
      await _createDownloadDb(from, 3);
      // 目标根的 download.db 是**目录**：seed 的 `File.copy` 必然抛异常。
      await Directory(p.join(to, kDownloadDatabaseFileName))
          .create(recursive: true);
      // 设置故意停在第三个根：任何"切换设置"都会改变它，便于断言未切换。
      appdata.settings[22] = stale;

      prepared = await debugPrepareDownloadMigrationForTest(
        capturedContext!,
        from: from,
        to: to,
      );
    });

    expect(prepared, isFalse, reason: 'seed 异常 ⇒ 前置失败');
    expect(lifecycle.calls, ['dispose', 'init'],
        reason: 'seed 前关过库，seed 失败后必须把库开回来');
    expect(
      appdata.settings[22].replaceAll('\\', '/'),
      stale.replaceAll('\\', '/'),
      reason: '前置失败不得切换下载目录设置',
    );
    expect(lifecycle.initCount, 1);
  });

  // 088 收官：新顺序的核心断言 —— 引擎没把库弄到位就**不许**切下载根。
  // 旧实现（prelude）在内容搬完之前就把 settings[22] 指向新根，用户中途
  // 失败时会被留在一个"配置指新根、内容在旧根"的半成品状态。
  testWidgets('搬完之后才切根：databaseSettled=false ⇒ settings 不动',
      (tester) async {
    final from = p.join(workspace.path, 'commit_old');
    final to = p.join(workspace.path, 'commit_new');
    final lifecycle = _FakeDownloadLifecycle(from);
    downloadManagerLifecycle = lifecycle;
    BuildContext? capturedContext;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            capturedContext = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.runAsync(() async {
      await Directory(to).create(recursive: true);
      appdata.settings[22] = from;
      final committed = await debugCommitDownloadMigrationRootForTest(
        capturedContext!,
        result: _migrationResult(DownloadDatabaseStatus.behind),
        from: from,
        to: to,
      );
      expect(committed, isFalse, reason: '库没到位不得切根');
    });
    expect(
      appdata.settings[22].replaceAll('\\', '/'),
      from.replaceAll('\\', '/'),
      reason: '迁移未完成时下载目录必须保持原值',
    );
    expect(lifecycle.calls, isEmpty, reason: '不切根就不该动活动库');
  });

  testWidgets('搬完之后才切根：databaseSettled=true ⇒ 写设置并换活动库',
      (tester) async {
    final from = p.join(workspace.path, 'commit_ok_old');
    final to = p.join(workspace.path, 'commit_ok_new');
    final lifecycle = _FakeDownloadLifecycle(from);
    downloadManagerLifecycle = lifecycle;
    BuildContext? capturedContext;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            capturedContext = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.runAsync(() async {
      await Directory(to).create(recursive: true);
      appdata.settings[22] = from;
      final committed = await debugCommitDownloadMigrationRootForTest(
        capturedContext!,
        result: _migrationResult(DownloadDatabaseStatus.ok),
        from: from,
        to: to,
      );
      expect(committed, isTrue, reason: '库到位就该切根');
    });
    expect(
      appdata.settings[22].replaceAll('\\', '/'),
      to.replaceAll('\\', '/'),
      reason: '搬完之后 settings[22] 才指向新根',
    );
    expect(lifecycle.calls, ['dispose', 'init'],
        reason: '活动库根变了，必须换到新库');
    expect(lifecycle.path?.replaceAll('\\', '/'), to.replaceAll('\\', '/'));
  });

  // 114：`completionCaveat` 必须真的出现在**用户看到的**提示里。
  //
  // 以前它只活在 `DownloadMigrationResult` 与日志中：用户看到「已转移 N 项」
  // 就以为旧目录可以删了，而 copy 模式从来没搬走 `download.db`。
  testWidgets('迁移完成提示追加「旧目录仍保留 download.db」（含行数）', (tester) async {
    final from = p.join(workspace.path, 'retain_old');
    final to = p.join(workspace.path, 'retain_new');
    BuildContext? capturedContext;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              capturedContext = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );

    await tester.runAsync(() async {
      await Directory(to).create(recursive: true);
      // 源根只剩 download.db：三态判定按设计忽略它 ⇒ `remaining == false`，
      // 于是走到「已完成」的提示分支 —— 保留意见必须在**这里**补上。
      await _createDownloadDb(from, 3);
      await debugReportDownloadMigrationResultForTest(
        capturedContext!,
        result: const DownloadMigrationResult(
          movedEntries: 3,
          skippedEntries: 0,
          failures: <String>[],
          stopped: false,
          databaseStatus: DownloadDatabaseStatus.ok,
          sourceDatabaseRetained: true,
          sourceDatabaseRows: 3,
        ),
        from: from,
        to: to,
      );
    });
    await tester.pump();

    expect(find.textContaining('已转移 3 项数据到新目录'), findsOneWidget);
    expect(find.textContaining('download.db'), findsOneWidget,
        reason: '旧目录里还留着一份库，用户必须知道');
    expect(find.textContaining('3 行'), findsOneWidget,
        reason: '行数也要报出来，用户才能对账');
  });

  testWidgets('源库没有留存 ⇒ 完成提示不提 download.db（提示不变成噪音）',
      (tester) async {
    final from = p.join(workspace.path, 'no_retain_old');
    final to = p.join(workspace.path, 'no_retain_new');
    BuildContext? capturedContext;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              capturedContext = context;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );

    await tester.runAsync(() async {
      await Directory(to).create(recursive: true);
      await Directory(from).create(recursive: true);
      await debugReportDownloadMigrationResultForTest(
        capturedContext!,
        result: const DownloadMigrationResult(
          movedEntries: 2,
          skippedEntries: 0,
          failures: <String>[],
          stopped: false,
          databaseStatus: DownloadDatabaseStatus.ok,
          sourceDatabaseRetained: false,
        ),
        from: from,
        to: to,
      );
    });
    await tester.pump();

    expect(find.textContaining('已转移 2 项数据到新目录'), findsOneWidget);
    expect(find.textContaining('download.db'), findsNothing,
        reason: '源根没有库时不该多出一句保留意见');
    expect(find.textContaining('旧目录仍保留'), findsNothing);
  });
}

/// 构造一个只关心库状态的迁移结果（其余字段无所谓）。
DownloadMigrationResult _migrationResult(DownloadDatabaseStatus status) =>
    DownloadMigrationResult(
      movedEntries: 1,
      skippedEntries: 0,
      failures: const <String>[],
      stopped: false,
      databaseStatus: status,
    );
