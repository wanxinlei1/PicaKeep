/// 「搬到本应用下载目录」进度页（89 §15.7 / §15.10 T6）的 widget 测试。
///
/// 真实 [VeneraMoveController] + 可控假引擎（不触真实文件 / SQLite）；
/// SharedPreferences 用 `setMockInitialValues` 的 InMemory store。
/// 覆盖：idle → running → done 的文案 / 进度条 / 计数、取消、续跑提示、
/// 失败与跳过明细、空清单、error、离页继续、`onDataChanged` 通知。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/venera_move.dart';
import 'package:picakeep/foundation/venera_move_controller.dart';
import 'package:picakeep/foundation/venera_move_pending.dart';
import 'package:picakeep/pages/venera_move_progress_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

VeneraMoveEntry _entry(String id, String name) => VeneraMoveEntry(
      id: id,
      title: name,
      subtitle: '',
      time: 0,
      directory: name,
      size: 0,
      json: '{}',
    );

/// 可控假引擎（实现 [VeneraMoveEngine] 的公开面）：
/// - `_entries`：当前可搬清单（moved 的会被移出，像真实暂存库）；
/// - `outcomes` / `reasons`：按 id 指定 moved / skipped / failed 与原因；
/// - `entryGates`：每条开头等测试放行的闸门（停在 running / 造取消用）；
/// - `throwOnMoveAll`：模拟引擎异常。
class _FakeMoveEngine implements VeneraMoveEngine {
  _FakeMoveEngine(List<VeneraMoveEntry> entries) : _entries = List.of(entries);

  final List<VeneraMoveEntry> _entries;
  final Map<String, VeneraMoveEntryStatus> outcomes =
      <String, VeneraMoveEntryStatus>{};
  final Map<String, String> reasons = <String, String>{};
  final List<Completer<void>> entryGates = <Completer<void>>[];
  final List<String> calls = <String>[];
  final List<String> warnings = <String>[];
  bool throwOnMoveAll = false;

  @override
  String get stagingRoot => '/fake/staging';

  @override
  String get targetRoot => '/fake/target';

  @override
  int get progressIntervalMs => 10;

  VeneraMoveEntry? _find(String id) {
    for (final entry in _entries) {
      if (entry.id == id) return entry;
    }
    return null;
  }

  @override
  Future<List<VeneraMoveEntry>> listMovableEntries() async {
    calls.add('listMovableEntries');
    return List<VeneraMoveEntry>.of(_entries);
  }

  @override
  Future<VeneraMoveEntryResult> moveById(String id) async {
    calls.add('moveById:$id');
    final entry = _find(id);
    if (entry == null) {
      return VeneraMoveEntryResult(
        id: id,
        name: id,
        status: VeneraMoveEntryStatus.failed,
        reason: 'venera 暂存库里没有这条下载记录（可能已搬走）',
      );
    }
    final status = outcomes[id] ?? VeneraMoveEntryStatus.moved;
    if (status == VeneraMoveEntryStatus.moved) {
      _entries.removeWhere((item) => item.id == id);
    }
    return VeneraMoveEntryResult(
      id: id,
      name: entry.name,
      status: status,
      reason: reasons[id] ?? '',
    );
  }

  @override
  Future<VeneraMoveEntryResult> moveEntry(VeneraMoveEntry entry) =>
      moveById(entry.id);

  @override
  Future<VeneraMoveResult> moveAll({
    void Function(VeneraMoveProgress progress)? onProgress,
    bool Function()? shouldStop,
  }) async {
    calls.add('moveAll');
    if (throwOnMoveAll) throw StateError('引擎炸了');
    final snapshot = List<VeneraMoveEntry>.of(_entries);
    final total = snapshot.length;
    final results = <VeneraMoveEntryResult>[];
    var moved = 0;
    var skipped = 0;
    var failed = 0;
    VeneraMoveProgress progress({
      required int done,
      required String currentEntry,
      required int entryIndex,
    }) =>
        VeneraMoveProgress(
          totalEntries: total,
          doneEntries: done,
          movedEntries: moved,
          skippedEntries: skipped,
          failedEntries: failed,
          currentEntry: currentEntry,
          entryIndex: entryIndex,
        );
    onProgress?.call(progress(
      done: 0,
      currentEntry: total > 0 ? snapshot.first.name : '',
      entryIndex: total > 0 ? 1 : 0,
    ));
    for (var i = 0; i < snapshot.length; i++) {
      if (shouldStop?.call() ?? false) {
        return VeneraMoveResult(
          entries: List<VeneraMoveEntryResult>.unmodifiable(results),
          totalEntries: total,
          stopped: true,
          warnings: List<String>.unmodifiable(warnings),
          remainingIds:
              snapshot.skip(i).map((entry) => entry.id).toList(growable: false),
        );
      }
      final entry = snapshot[i];
      onProgress?.call(progress(
        done: i,
        currentEntry: entry.name,
        entryIndex: i + 1,
      ));
      if (entryGates.isNotEmpty) {
        await entryGates.removeAt(0).future;
      }
      final status = outcomes[entry.id] ?? VeneraMoveEntryStatus.moved;
      if (status == VeneraMoveEntryStatus.moved) {
        _entries.removeWhere((item) => item.id == entry.id);
        moved++;
      } else if (status == VeneraMoveEntryStatus.skipped) {
        skipped++;
      } else {
        failed++;
      }
      results.add(VeneraMoveEntryResult(
        id: entry.id,
        name: entry.name,
        status: status,
        reason: reasons[entry.id] ?? '',
      ));
      onProgress?.call(progress(
        done: i + 1,
        currentEntry: entry.name,
        entryIndex: i + 1,
      ));
    }
    return VeneraMoveResult(
      entries: List<VeneraMoveEntryResult>.unmodifiable(results),
      totalEntries: total,
      warnings: List<String>.unmodifiable(warnings),
    );
  }
}

VeneraMoveController _controllerFor(
  _FakeMoveEngine engine, {
  void Function()? onDataChanged,
}) {
  final controller = VeneraMoveController(
    engineFactory: (s, t) => engine,
    stagingRootLoader: () async => '/fake/staging',
    targetRootLoader: () async => '/fake/target',
    onDataChanged: onDataChanged ?? () {},
    progressIntervalMs: 1,
  );
  addTearDown(controller.dispose);
  return controller;
}

Future<void> _pumpPage(
  WidgetTester tester,
  VeneraMoveController controller,
) async {
  await tester.binding.setSurfaceSize(const Size(420, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(home: VeneraMoveProgressPage(controller: controller)),
  );
  await tester.pumpAndSettle();
}

Finder _inKey(String key, String text) => find.descendant(
      of: find.byKey(ValueKey(key)),
      matching: find.text(text),
      matchRoot: true,
    );

String _pendingJson({
  List<String> pendingIds = const <String>[],
  List<String> failedIds = const <String>[],
}) =>
    jsonEncode(<String, Object?>{
      'schema': 1,
      'stagingRoot': '/fake/staging',
      'targetRoot': '/fake/target',
      'pendingIds': pendingIds,
      'failedIds': failedIds,
      'updatedAt': 1,
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('idle：未开始显示「开始搬」与说明；不显示取消 / 进度', (tester) async {
    final engine = _FakeMoveEngine(<VeneraMoveEntry>[_entry('nhentai1', '作品一')]);
    final controller = _controllerFor(engine);
    await _pumpPage(tester, controller);

    expect(
      _inKey('venera-move-status-title', '准备搬到本应用下载目录'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('venera-move-start')), findsOneWidget);
    expect(find.byKey(const ValueKey('venera-move-cancel')), findsNothing);
    expect(find.byKey(const ValueKey('venera-move-progress-bar')), findsNothing);
    expect(find.byKey(const ValueKey('venera-move-pending')), findsNothing);
    expect(find.byKey(const ValueKey('venera-move-how-it-works')), findsOneWidget);
    expect(engine.calls, isEmpty, reason: '进入页面不自动开始');
    expect(tester.takeException(), isNull);
  });

  testWidgets('running：进度条 / 当前条目 / 计数 / 取消；完成后汇总与通知', (tester) async {
    var notified = 0;
    final engine = _FakeMoveEngine(<VeneraMoveEntry>[
      _entry('nhentai1', '作品一'),
      _entry('nhentai2', '作品二'),
    ]);
    final gate1 = Completer<void>();
    final gate2 = Completer<void>();
    engine.entryGates
      ..add(gate1)
      ..add(gate2);
    final controller = _controllerFor(engine, onDataChanged: () => notified++);
    await _pumpPage(tester, controller);

    await tester.tap(find.byKey(const ValueKey('venera-move-start')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));

    expect(
      _inKey('venera-move-status-title', '正在搬到本应用下载目录…'),
      findsOneWidget,
    );
    expect(
      _inKey('venera-move-progress-text', '已完成 0 / 2 条'),
      findsOneWidget,
    );
    expect(_inKey('venera-move-progress-index', '第 1 / 2 条'), findsOneWidget);
    expect(_inKey('venera-move-current-entry', '作品一'), findsOneWidget);
    expect(find.byKey(const ValueKey('venera-move-cancel')), findsOneWidget);
    expect(find.byKey(const ValueKey('venera-move-start')), findsNothing);
    expect(find.byKey(const ValueKey('venera-move-leave-hint')), findsOneWidget);
    final bar = tester.widget<LinearProgressIndicator>(
      find.byKey(const ValueKey('venera-move-progress-bar')),
    );
    expect(bar.value, 0.0);
    expect(_inKey('venera-move-count-moved', '0'), findsOneWidget);

    // 第 1 条完成 → 当前条目变成第 2 条、进度 1/2。
    gate1.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(
      _inKey('venera-move-progress-text', '已完成 1 / 2 条'),
      findsOneWidget,
    );
    expect(_inKey('venera-move-progress-index', '第 2 / 2 条'), findsOneWidget);
    expect(_inKey('venera-move-current-entry', '作品二'), findsOneWidget);
    expect(_inKey('venera-move-count-moved', '1'), findsOneWidget);
    expect(
      tester
          .widget<LinearProgressIndicator>(
            find.byKey(const ValueKey('venera-move-progress-bar')),
          )
          .value,
      0.5,
    );
    expect(notified, 0, reason: '没搬完前不发数据变更通知');

    gate2.complete();
    await tester.pumpAndSettle();

    expect(_inKey('venera-move-status-title', '搬迁完成'), findsOneWidget);
    expect(
      _inKey('venera-move-summary', '共 2 条：搬了 2 条 / 跳过 0 条 / 失败 0 条'),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('venera-move-all-clear')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('venera-move-done')), findsOneWidget);
    expect(find.byKey(const ValueKey('venera-move-cancel')), findsNothing);
    expect(find.byKey(const ValueKey('venera-move-pending')), findsNothing);
    expect(notified, 1, reason: '批量结束且有搬成 → 发一次数据变更通知');
    expect(tester.takeException(), isNull);
  });

  testWidgets('取消：取消按钮 → 正在取消… → 已取消（已搬保留、剩余提示继续）', (tester) async {
    var notified = 0;
    final engine = _FakeMoveEngine(<VeneraMoveEntry>[
      _entry('nhentai1', '作品一'),
      _entry('nhentai2', '作品二'),
    ]);
    final gate1 = Completer<void>();
    engine.entryGates.add(gate1); // 第 1 条挂住
    final controller = _controllerFor(engine, onDataChanged: () => notified++);
    await _pumpPage(tester, controller);

    await tester.tap(find.byKey(const ValueKey('venera-move-start')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));

    await tester.tap(find.byKey(const ValueKey('venera-move-cancel')));
    await tester.pump();
    expect(
      _inKey('venera-move-status-title', '正在取消搬迁…'),
      findsOneWidget,
    );
    expect(_inKey('venera-move-cancel', '正在取消…'), findsOneWidget);
    final cancelButton = tester.widget<OutlinedButton>(
      find.byKey(const ValueKey('venera-move-cancel')),
    );
    expect(cancelButton.onPressed, isNull, reason: '正在取消时按钮禁用');
    expect(controller.isCancelling, isTrue);

    // 放行当前条目：做完就不开始下一个，进入 cancelled。
    gate1.complete();
    await tester.pumpAndSettle();

    expect(_inKey('venera-move-status-title', '已取消搬迁'), findsOneWidget);
    expect(
      _inKey('venera-move-summary', '共 2 条：搬了 1 条 / 跳过 0 条 / 失败 0 条'),
      findsOneWidget,
    );
    expect(
      _inKey('venera-move-pending-text', '还有 1 条没有搬完'),
      findsOneWidget,
    );
    expect(_inKey('venera-move-resume', '继续搬（1 条）'), findsOneWidget);
    expect(find.byKey(const ValueKey('venera-move-done')), findsOneWidget);
    expect(notified, 1, reason: '取消前已搬成 1 条 → 发数据变更通知');

    // 继续：重新扫描可搬清单（只剩第 2 条）并搬完。
    await tester.tap(find.byKey(const ValueKey('venera-move-resume')));
    await tester.pumpAndSettle();
    expect(_inKey('venera-move-status-title', '搬迁完成'), findsOneWidget);
    expect(
      _inKey('venera-move-summary', '共 1 条：搬了 1 条 / 跳过 0 条 / 失败 0 条'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('venera-move-pending')), findsNothing);
    expect(engine.calls.where((call) => call == 'moveAll').length, 2);
    expect(notified, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('重启续跑：有 pending → 提示「上次有未完成的搬迁（N 条）」+ 继续；不自动跑', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      kVeneraMovePendingPrefsKey: _pendingJson(
        pendingIds: <String>['nhentai1', 'nhentai2'],
        failedIds: <String>['nhentai1'],
      ),
    });
    final engine = _FakeMoveEngine(<VeneraMoveEntry>[
      _entry('nhentai1', '作品一'),
      _entry('nhentai2', '作品二'),
    ]);
    final controller = _controllerFor(engine);
    await _pumpPage(tester, controller);

    expect(
      _inKey('venera-move-status-title', '上次有未完成的搬迁（2 条）'),
      findsOneWidget,
    );
    expect(
      _inKey('venera-move-pending-text', '上次有未完成的搬迁（2 条）'),
      findsOneWidget,
    );
    expect(find.textContaining('其中 1 条上次失败'), findsOneWidget);
    expect(_inKey('venera-move-resume', '继续搬（2 条）'), findsOneWidget);
    expect(find.byKey(const ValueKey('venera-move-start')), findsNothing);
    expect(engine.calls, isEmpty, reason: '进页只提示，不自动重跑');

    // 忽略：清掉提示（不删文件），回到可手动开始的 idle 态。
    await tester.tap(find.byKey(const ValueKey('venera-move-clear-pending')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('venera-move-pending')), findsNothing);
    expect(find.byKey(const ValueKey('venera-move-start')), findsOneWidget);
    expect(
      _inKey('venera-move-status-title', '准备搬到本应用下载目录'),
      findsOneWidget,
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(kVeneraMovePendingPrefsKey), isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('重启续跑：点「继续搬」走 start()（幂等重扫）', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      kVeneraMovePendingPrefsKey: _pendingJson(
        pendingIds: <String>['nhentai1'],
      ),
    });
    final engine = _FakeMoveEngine(<VeneraMoveEntry>[
      _entry('nhentai1', '作品一'),
    ]);
    final controller = _controllerFor(engine);
    await _pumpPage(tester, controller);

    await tester.tap(find.byKey(const ValueKey('venera-move-resume')));
    await tester.pumpAndSettle();
    expect(_inKey('venera-move-status-title', '搬迁完成'), findsOneWidget);
    expect(
      _inKey('venera-move-summary', '共 1 条：搬了 1 条 / 跳过 0 条 / 失败 0 条'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('venera-move-pending')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('失败 / 跳过明细 + warnings；未搬成因显示继续', (tester) async {
    final engine = _FakeMoveEngine(<VeneraMoveEntry>[
      _entry('nhentai1', '作品一'),
      _entry('nhentai2', '作品二'),
      _entry('jm3', '作品三'),
    ]);
    engine.outcomes['nhentai2'] = VeneraMoveEntryStatus.skipped;
    engine.reasons['nhentai2'] = '本应用下载库已有同作品：nhentai2';
    engine.outcomes['jm3'] = VeneraMoveEntryStatus.failed;
    engine.reasons['jm3'] = '复制失败：磁盘已满';
    engine.warnings.add('未能写入目标下载根 .nomedia（继续搬迁）：/fake/target');
    await _pumpPage(tester, _controllerFor(engine));

    await tester.tap(find.byKey(const ValueKey('venera-move-start')));
    await tester.pumpAndSettle();

    expect(
      _inKey('venera-move-status-title', '搬迁完成，有 1 条没搬成'),
      findsOneWidget,
    );
    expect(
      _inKey('venera-move-summary', '共 3 条：搬了 1 条 / 跳过 1 条 / 失败 1 条'),
      findsOneWidget,
    );
    // 计数卡
    expect(_inKey('venera-move-count-moved', '1'), findsOneWidget);
    expect(_inKey('venera-move-count-skipped', '1'), findsOneWidget);
    expect(_inKey('venera-move-count-failed', '1'), findsOneWidget);
    // warnings
    expect(
      find.byKey(const ValueKey('venera-move-warnings')),
      findsOneWidget,
    );
    expect(
      find.textContaining('未能写入目标下载根 .nomedia'),
      findsOneWidget,
    );
    // 失败明细：name + reason
    expect(
      find.byKey(const ValueKey('venera-move-failed-jm3')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('venera-move-failed-jm3')),
        matching: find.text('作品三'),
      ),
      findsOneWidget,
    );
    expect(find.text('复制失败：磁盘已满'), findsOneWidget);
    // 跳过明细
    expect(
      find.byKey(const ValueKey('venera-move-skipped-nhentai2')),
      findsOneWidget,
    );
    expect(find.text('本应用下载库已有同作品：nhentai2'), findsOneWidget);
    // 失败的那一条还在 → pending（1 条）→ 继续按钮 + 完成
    expect(_inKey('venera-move-pending-text', '还有 1 条没有搬完'), findsOneWidget);
    expect(find.byKey(const ValueKey('venera-move-resume')), findsOneWidget);
    expect(find.byKey(const ValueKey('venera-move-done')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('空清单：开始后直接 done 0 条，显示「没有可搬的条目」', (tester) async {
    final engine = _FakeMoveEngine(const <VeneraMoveEntry>[]);
    await _pumpPage(tester, _controllerFor(engine));

    await tester.tap(find.byKey(const ValueKey('venera-move-start')));
    await tester.pumpAndSettle();

    expect(_inKey('venera-move-status-title', '没有可搬的条目'), findsOneWidget);
    expect(
      _inKey('venera-move-summary', '共 0 条：搬了 0 条 / 跳过 0 条 / 失败 0 条'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('venera-move-all-clear')), findsNothing);
    expect(find.byKey(const ValueKey('venera-move-done')), findsOneWidget);
    expect(engine.calls, contains('moveAll'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('error：启动失败显示原因 + 重试；重试可恢复', (tester) async {
    final engine = _FakeMoveEngine(<VeneraMoveEntry>[_entry('nhentai1', '作品一')]);
    engine.throwOnMoveAll = true;
    await _pumpPage(tester, _controllerFor(engine));

    await tester.tap(find.byKey(const ValueKey('venera-move-start')));
    await tester.pumpAndSettle();

    expect(_inKey('venera-move-status-title', '搬迁出错了'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('venera-move-error-message')),
      findsOneWidget,
    );
    expect(find.textContaining('引擎炸了'), findsOneWidget);
    expect(find.byKey(const ValueKey('venera-move-retry')), findsOneWidget);
    expect(find.byKey(const ValueKey('venera-move-done')), findsOneWidget);
    expect(find.byKey(const ValueKey('venera-move-progress-bar')), findsNothing);

    // 修好后重试：同一控制器（error → running → done）。
    engine.throwOnMoveAll = false;
    await tester.tap(find.byKey(const ValueKey('venera-move-retry')));
    await tester.pumpAndSettle();
    expect(_inKey('venera-move-status-title', '搬迁完成'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('离页继续：pop 后后台仍跑完；再次进入看到完成结果', (tester) async {
    final engine = _FakeMoveEngine(<VeneraMoveEntry>[_entry('nhentai1', '作品一')]);
    final gate = Completer<void>();
    engine.entryGates.add(gate);
    final controller = _controllerFor(engine);
    await tester.binding.setSurfaceSize(const Size(420, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            key: const ValueKey('open-progress'),
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute<void>(
                builder: (_) => VeneraMoveProgressPage(controller: controller),
              ),
            ),
            child: const Text('打开进度'),
          ),
        ),
      ),
    ));
    await tester.tap(find.byKey(const ValueKey('open-progress')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('venera-move-start')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(_inKey('venera-move-status-title', '正在搬到本应用下载目录…'),
        findsOneWidget);

    // 离页：页面 dispose，控制器仍在后台跑。
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('venera-move-status-title')), findsNothing);
    expect(find.byKey(const ValueKey('open-progress')), findsOneWidget);
    expect(controller.isRunning, isTrue);

    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(controller.status, VeneraMoveStatus.done);

    // 再次进入：直接看到当前（已完成）结果。
    await tester.tap(find.byKey(const ValueKey('open-progress')));
    await tester.pumpAndSettle();
    expect(_inKey('venera-move-status-title', '搬迁完成'), findsOneWidget);
    expect(
      _inKey('venera-move-summary', '共 1 条：搬了 1 条 / 跳过 0 条 / 失败 0 条'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
