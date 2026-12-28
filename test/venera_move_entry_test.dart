/// 「已匹配」页的搬迁入口（89 §15.7 / §15.10 T7）widget 测试。
///
/// 真实 `VeneraMatchStore`（临时库）+ 真实页面；搬迁控制器用假引擎（不触真实
/// 文件 / SQLite）；「可搬清单」注入 `engine.listMovableEntries` 控制。
/// 覆盖：全部搬按钮 / 确认框（move 文案） / 取消不跑 / 确认启动并进进度页 /
/// 返回后列表刷新、行内「搬这一条」（成功 / 跳过 / 失败 + SnackBar + 已匹配
/// 里消失）、无可搬条目提示、后台跑完的横幅与刷新、`removeEntries`。
library;

import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_open;

import 'package:picakeep/comic_source/comic_source.dart' show ComicSource;
import 'package:picakeep/foundation/venera_import_matcher.dart'
    show VeneraCoveredItem;
import 'package:picakeep/foundation/venera_match_store.dart';
import 'package:picakeep/foundation/venera_match_sync.dart';
import 'package:picakeep/foundation/venera_move.dart';
import 'package:picakeep/foundation/venera_move_controller.dart';
import 'package:picakeep/pages/venera_import_management_page.dart';

VeneraMoveEntry _entry(String id, String name) => VeneraMoveEntry(
      id: id,
      title: name,
      subtitle: '',
      time: 0,
      directory: name,
      size: 0,
      json: '{}',
    );

/// 记录调用 / 可设结果的假搬迁引擎（不触真实文件 / SQLite）。
class _FakeMoveEngine implements VeneraMoveEngine {
  _FakeMoveEngine(List<VeneraMoveEntry> entries) : _entries = List.of(entries);

  final List<VeneraMoveEntry> _entries;
  final Map<String, VeneraMoveEntryStatus> outcomes =
      <String, VeneraMoveEntryStatus>{};
  final Map<String, String> reasons = <String, String>{};
  final List<String> calls = <String>[];
  final List<String> roots = <String>[];

  /// 非 null 时 `moveAll` 在开始后等它完成（测「正在搬 / 后台跑完」）。
  Completer<void>? moveAllGate;

  List<VeneraMoveEntry> get remaining =>
      List<VeneraMoveEntry>.unmodifiable(_entries);

  @override
  String get stagingRoot => '/fake/staging';

  @override
  String get targetRoot => '/fake/target';

  @override
  int get progressIntervalMs => 10;

  @override
  Future<List<VeneraMoveEntry>> listMovableEntries() async {
    calls.add('listMovableEntries');
    return List<VeneraMoveEntry>.of(_entries);
  }

  Future<VeneraMoveEntryResult> _resultFor(
    VeneraMoveEntry entry, {
    required String call,
  }) async {
    calls.add(call);
    final status = outcomes[entry.id] ?? VeneraMoveEntryStatus.moved;
    if (status == VeneraMoveEntryStatus.moved) {
      _entries.removeWhere((item) => item.id == entry.id);
    }
    return VeneraMoveEntryResult(
      id: entry.id,
      name: entry.name,
      status: status,
      reason: reasons[entry.id] ?? '',
    );
  }

  @override
  Future<VeneraMoveEntryResult> moveById(String id) async {
    final found = _entries.where((entry) => entry.id == id).toList();
    if (found.isEmpty) {
      calls.add('moveById:$id');
      return VeneraMoveEntryResult(
        id: id,
        name: id,
        status: VeneraMoveEntryStatus.failed,
        reason: 'venera 暂存库里没有这条下载记录（可能已搬走）',
      );
    }
    return _resultFor(found.first, call: 'moveById:$id');
  }

  @override
  Future<VeneraMoveEntryResult> moveEntry(VeneraMoveEntry entry) =>
      _resultFor(entry, call: 'moveEntry:${entry.id}');

  @override
  Future<VeneraMoveResult> moveAll({
    void Function(VeneraMoveProgress progress)? onProgress,
    bool Function()? shouldStop,
  }) async {
    calls.add('moveAll');
    final gate = moveAllGate;
    if (gate != null) await gate.future;
    final snapshot = List<VeneraMoveEntry>.of(_entries);
    final results = <VeneraMoveEntryResult>[];
    var moved = 0;
    var skipped = 0;
    var failed = 0;
    for (var i = 0; i < snapshot.length; i++) {
      final entry = snapshot[i];
      onProgress?.call(VeneraMoveProgress(
        totalEntries: snapshot.length,
        doneEntries: i,
        movedEntries: moved,
        skippedEntries: skipped,
        failedEntries: failed,
        currentEntry: entry.name,
        entryIndex: i + 1,
      ));
      final result = await _resultFor(entry, call: 'moveAll:${entry.id}');
      results.add(result);
      switch (result.status) {
        case VeneraMoveEntryStatus.moved:
          moved++;
        case VeneraMoveEntryStatus.skipped:
          skipped++;
        case VeneraMoveEntryStatus.failed:
          failed++;
      }
      onProgress?.call(VeneraMoveProgress(
        totalEntries: snapshot.length,
        doneEntries: i + 1,
        movedEntries: moved,
        skippedEntries: skipped,
        failedEntries: failed,
        currentEntry: entry.name,
        entryIndex: i + 1,
      ));
    }
    return VeneraMoveResult(
      entries: List<VeneraMoveEntryResult>.unmodifiable(results),
      totalEntries: snapshot.length,
    );
  }
}

/// 测试用假进度页（不触真实页面 / 定时器）。
Widget _fakeProgressPage(BuildContext context) => Scaffold(
      appBar: AppBar(title: const Text('FAKE_MOVE_PROGRESS')),
      body: const Center(child: Text('fake progress')),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  if (Platform.isWindows) {
    sqlite_open.open.overrideFor(
      sqlite_open.OperatingSystem.windows,
      () => ffi.DynamicLibrary.open(
        p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
      ),
    );
  }

  late Directory workspace;
  late String root;
  late VeneraMatchStore store;
  var tick = 0;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    workspace =
        await Directory.systemTemp.createTemp('pk_venera_move_entry_');
    root = p.join(workspace.path, 'venera_root');
    Directory(root).createSync(recursive: true);
    tick = 0;
    store = VeneraMatchStore(
      dbPath: p.join(workspace.path, 'data', VeneraMatchStore.fileName),
      now: () => DateTime.fromMillisecondsSinceEpoch(1700000000000 + tick++),
    );
  });

  tearDown(() async {
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上 SQLite 句柄偶尔延迟释放；残留交给系统临时目录清理。
    }
  });

  Future<void> addCoveredEntry(String id, String name) async {
    await store.insertBaselineEntry(
      rootPath: root,
      entryId: id,
      directoryName: name,
      covered: true,
      sourceKey: 'nhentai',
      comicId: id.replaceAll(RegExp(r'[^0-9]'), ''),
      title: name,
    );
  }

  VeneraMoveController controllerFor(
    _FakeMoveEngine engine, {
    void Function()? onDataChanged,
  }) {
    final controller = VeneraMoveController(
      engineFactory: (stagingRoot, targetRoot) {
        engine.roots.add('$stagingRoot -> $targetRoot');
        return engine;
      },
      stagingRootLoader: () async => root,
      targetRootLoader: () async => '/fake/target',
      onDataChanged: onDataChanged ?? () {},
      progressIntervalMs: 1,
    );
    addTearDown(controller.dispose);
    return controller;
  }

  VeneraImportManagementPage pageFor(
    VeneraMoveController controller, {
    required Future<List<VeneraMoveEntry>> Function() listMovableEntries,
    WidgetBuilder? moveProgressPageBuilder,
  }) {
    return VeneraImportManagementPage(
      repository: store,
      readStagingRoot: () async => root,
      syncStaging: ({
        String? rootPath,
        Map<String, VeneraCoveredItem>? coverageIndex,
        bool replaceFavoriteClues = false,
        bool exactFavoriteClues = false,
      }) async =>
          VeneraMatchSyncResult(
            status: VeneraMatchSyncStatus.synced,
            rootPath: rootPath,
          ),
      manualSources: const <ComicSource>[],
      moveController: controller,
      listMovableEntries: listMovableEntries,
      moveProgressPageBuilder: moveProgressPageBuilder ?? _fakeProgressPage,
    );
  }

  Future<void> pumpPage(WidgetTester tester, Widget page) async {
    await tester.binding.setSurfaceSize(const Size(820, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: page));
    await tester.pumpAndSettle();
  }

  testWidgets('全部搬：按钮 / 确认框 move 文案 / 取消不跑 / 确认启动并进进度页 / 返回刷新', (tester) async {
    await addCoveredEntry('nhentai501', '归一作品');
    var notified = 0;
    final engine = _FakeMoveEngine(<VeneraMoveEntry>[
      _entry('nhentai501', '归一作品'),
    ]);
    final controller = controllerFor(engine, onDataChanged: () => notified++);
    await pumpPage(
      tester,
      pageFor(
        controller,
        listMovableEntries: () => engine.listMovableEntries(),
      ),
    );

    // 有可搬条目：按钮在、行内「搬这一条」在。
    expect(find.byKey(const ValueKey('venera-move-all')), findsOneWidget);
    expect(find.textContaining('全部搬到本应用下载目录'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('venera-move-row-nhentai501')),
      findsOneWidget,
    );

    // 确认框：明确是 move、venera 原应用里将不再显示。
    await tester.tap(find.byKey(const ValueKey('venera-move-all')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('venera-move-all-dialog')), findsOneWidget);
    expect(find.textContaining('是移动，不是复制'), findsOneWidget);
    expect(
      find.textContaining(
        '搬到本应用下载目录后，venera 原应用里将不再显示这些已下载条目（可能显示为空白）。',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('已有同作品或同名目录时会自动跳过'), findsOneWidget);

    // 取消：不启动、不跳页。
    await tester.tap(find.byKey(const ValueKey('venera-move-all-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('venera-move-all-dialog')), findsNothing);
    expect(
      engine.calls.where((call) => call.startsWith('moveAll')),
      isEmpty,
      reason: '取消确认框不启动搬迁',
    );
    expect(
      engine.calls.where((call) => call.startsWith('moveById')),
      isEmpty,
    );
    expect(controller.status, VeneraMoveStatus.idle);
    expect(find.text('FAKE_MOVE_PROGRESS'), findsNothing);

    // 确认：启动控制器 → 进进度页。
    await tester.tap(find.byKey(const ValueKey('venera-move-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('venera-move-all-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('FAKE_MOVE_PROGRESS'), findsOneWidget);
    expect(engine.calls, contains('listMovableEntries'));
    expect(engine.calls, contains('moveAll'));
    expect(controller.status, VeneraMoveStatus.done);
    expect(controller.result?.moved, 1);
    expect(notified, 1);
    expect(engine.roots, hasLength(1));
    expect(engine.roots.first.startsWith(root), isTrue,
        reason: 'staging 根来自页面当前根：${engine.roots.first}');
    expect(engine.roots.first.endsWith('-> /fake/target'), isTrue);

    // 返回：已搬条目从匹配表 / 列表里消失。
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('venera-match-row-nhentai501')),
      findsNothing,
      reason: '搬走后从「已匹配」里消失',
    );
    expect(find.byKey(const ValueKey('venera-move-all')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有可搬条目：不显示「全部搬」按钮 + 显示说明；行内按钮不显示', (tester) async {
    await addCoveredEntry('nhentai502', '未归一作品');
    final engine = _FakeMoveEngine(const <VeneraMoveEntry>[]);
    final controller = controllerFor(engine);
    await pumpPage(
      tester,
      pageFor(
        controller,
        listMovableEntries: () => engine.listMovableEntries(),
      ),
    );

    expect(find.byKey(const ValueKey('venera-move-all')), findsNothing);
    expect(find.byKey(const ValueKey('venera-move-empty-hint')), findsOneWidget);
    expect(find.textContaining('没有可搬的条目'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('venera-move-row-nhentai502')),
      findsNothing,
      reason: '不在可搬清单里的行不显示「搬这一条」',
    );
    // 条目本身仍正常显示在列表里（不属于搬迁的不管）。
    expect(
      find.byKey(const ValueKey('venera-match-row-nhentai502')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('搬这一条·成功：SnackBar + 已匹配里消失 + 数据变更通知；不可搬行无按钮', (tester) async {
    await addCoveredEntry('nhentai501', '归一作品');
    await addCoveredEntry('venera_raw1', '未归一条目');
    var notified = 0;
    final engine = _FakeMoveEngine(<VeneraMoveEntry>[
      _entry('nhentai501', '归一作品'),
    ]);
    final controller = controllerFor(engine, onDataChanged: () => notified++);
    await pumpPage(
      tester,
      pageFor(
        controller,
        listMovableEntries: () => engine.listMovableEntries(),
      ),
    );

    expect(
      find.byKey(const ValueKey('venera-move-row-nhentai501')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('venera-move-row-venera_raw1')),
      findsNothing,
      reason: '未归一的 venera_ 行不显示「搬这一条」',
    );

    await tester.tap(find.byKey(const ValueKey('venera-move-row-nhentai501')));
    await tester.pumpAndSettle();

    expect(
      find.text('「归一作品」已搬到本应用下载目录'),
      findsOneWidget,
      reason: '成功 SnackBar',
    );
    expect(engine.calls, contains('moveById:nhentai501'));
    expect(notified, 1);
    expect(
      find.byKey(const ValueKey('venera-match-row-nhentai501')),
      findsNothing,
      reason: '搬好后该条从已匹配里消失',
    );
    expect(
      find.byKey(const ValueKey('venera-match-row-venera_raw1')),
      findsOneWidget,
      reason: '其它行不受影响',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('搬这一条·跳过：SnackBar 原因，条目保留、不发数据变更通知', (tester) async {
    await addCoveredEntry('nhentai503', '撞车作品');
    var notified = 0;
    final engine = _FakeMoveEngine(<VeneraMoveEntry>[
      _entry('nhentai503', '撞车作品'),
    ]);
    engine.outcomes['nhentai503'] = VeneraMoveEntryStatus.skipped;
    engine.reasons['nhentai503'] = '本应用下载库已有同作品：nhentai503';
    final controller = controllerFor(engine, onDataChanged: () => notified++);
    await pumpPage(
      tester,
      pageFor(
        controller,
        listMovableEntries: () => engine.listMovableEntries(),
      ),
    );

    await tester.tap(find.byKey(const ValueKey('venera-move-row-nhentai503')));
    await tester.pumpAndSettle();

    expect(
      find.text('已跳过「撞车作品」：本应用下载库已有同作品：nhentai503'),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('venera-match-row-nhentai503')),
      findsOneWidget,
      reason: '跳过的没过搬 → 仍在列表',
    );
    expect(notified, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('搬这一条·失败：SnackBar 带原因，条目保留', (tester) async {
    await addCoveredEntry('jm3', '失败作品');
    final engine = _FakeMoveEngine(<VeneraMoveEntry>[
      _entry('jm3', '失败作品'),
    ]);
    engine.outcomes['jm3'] = VeneraMoveEntryStatus.failed;
    engine.reasons['jm3'] = '复制失败：磁盘已满';
    final controller = controllerFor(engine);
    await pumpPage(
      tester,
      pageFor(
        controller,
        listMovableEntries: () => engine.listMovableEntries(),
      ),
    );

    await tester.tap(find.byKey(const ValueKey('venera-move-row-jm3')));
    await tester.pumpAndSettle();

    expect(find.text('「失败作品」没搬成：复制失败：磁盘已满'), findsOneWidget);
    expect(find.byKey(const ValueKey('venera-match-row-jm3')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('离页继续：返回后显示运行中横幅；后台跑完自动刷新列表并收起横幅', (tester) async {
    await addCoveredEntry('nhentai504', '后台作品');
    final gate = Completer<void>();
    final engine = _FakeMoveEngine(<VeneraMoveEntry>[
      _entry('nhentai504', '后台作品'),
    ]);
    engine.moveAllGate = gate;
    final controller = controllerFor(engine);
    await pumpPage(
      tester,
      pageFor(
        controller,
        listMovableEntries: () => engine.listMovableEntries(),
      ),
    );

    await tester.tap(find.byKey(const ValueKey('venera-move-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('venera-move-all-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('FAKE_MOVE_PROGRESS'), findsOneWidget);
    expect(controller.isRunning, isTrue);

    // 离页回到已匹配：横幅提示正在搬 + 「查看进度」入口；条目还在。
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('venera-move-running-banner')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('venera-move-view-progress')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('venera-match-row-nhentai504')),
      findsOneWidget,
    );

    // 后台完成 → 控制器通知 → 横幅收起、已搬条目消失。
    gate.complete();
    await tester.pumpAndSettle();
    expect(controller.status, VeneraMoveStatus.done);
    expect(
      find.byKey(const ValueKey('venera-move-running-banner')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('venera-match-row-nhentai504')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  test('VeneraMatchStore.removeEntries：只删传进来的 id，返回删除行数', () async {
    await addCoveredEntry('nhentai601', '六十壹');
    await addCoveredEntry('nhentai602', '六十贰');
    await addCoveredEntry('nhentai603', '六十叁');
    expect(await store.counts(rootPath: root), isNotEmpty);

    final removed = await store.removeEntries(
      rootPath: root,
      entryIds: <String>['nhentai601', 'nhentai699', ' '],
    );
    expect(removed, 1);
    expect(
      await store.entry(rootPath: root, entryId: 'nhentai601'),
      isNull,
    );
    expect(
      await store.entry(rootPath: root, entryId: 'nhentai602'),
      isNotNull,
    );
    expect(
      await store.entry(rootPath: root, entryId: 'nhentai603'),
      isNotNull,
    );
    // 再删一次（已删 / 不存在）→ 0；空列表 / 空根 → 0。
    expect(
      await store.removeEntries(
        rootPath: root,
        entryIds: <String>['nhentai601'],
      ),
      0,
    );
    expect(
      await store.removeEntries(rootPath: root, entryIds: <String>[]),
      0,
    );
    expect(
      await store.removeEntries(rootPath: '  ', entryIds: <String>['x']),
      0,
    );
  });
}
