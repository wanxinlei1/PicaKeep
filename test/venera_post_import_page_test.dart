// 导入后「更新信息 + 匹配」进度页（124 §124.16）的 widget 测试。
//
// 真实 IO 全走注入：更新信息 runner / 匹配执行器 / 匹配库 / 选夹弹层 / 管理页
// 都是替身；FakeAsync 里不碰真实网络与真实文件。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:picakeep/foundation/local_favorites_update.dart'
    show LocalFavoriteUpdateReport;
import 'package:picakeep/foundation/venera_download_list.dart'
    show VeneraDownloadListOutcome;
import 'package:picakeep/foundation/venera_manual_download_list.dart'
    show
        VeneraDownloadListFolderOption,
        loadVeneraManualDownloadListSelection;
import 'package:picakeep/foundation/venera_match_precheck.dart'
    show VeneraMatchPrecheckProbe, VeneraMatchNhentaiStatus;
import 'package:picakeep/foundation/venera_match_runner.dart'
    show
        VeneraMatchBatchReport,
        VeneraMatchBatchScope,
        VeneraMatchProgress,
        VeneraMatchRunner,
        VeneraMatchSingleResult,
        VeneraMatchStage;
import 'package:picakeep/foundation/venera_match_store.dart'
    show VeneraMatchEntry, VeneraMatchState, VeneraMatchStore;
import 'package:picakeep/pages/settings/venera_post_import_page.dart';

const String _root = r'D:\venera_root_post_import';
const String _folder = 'PicaKeep-已下载';

bool _alwaysTrue(String _) => true;
String _identity(String value) => value;
String? _identityNullable(String value) => value;
VeneraMatchNhentaiStatus? _noNhentai() => null;

/// 预检全部放过的探针（测试只关心流程，不关心真实源可用性）。
const VeneraMatchPrecheckProbe _noIssueProbe = VeneraMatchPrecheckProbe(
  sourceEnabled: _alwaysTrue,
  resolveSource: _identityNullable,
  nhentaiStatus: _noNhentai,
  sourceDisplayName: _identity,
  searchSourceUsable: _alwaysTrue,
);

/// 让预检报一条「来源不可用」的探针（覆盖预检弹窗分支）。
const VeneraMatchPrecheckProbe _unavailableProbe = VeneraMatchPrecheckProbe(
  sourceEnabled: _alwaysFalse,
  resolveSource: _identityNullable,
  nhentaiStatus: _noNhentai,
  sourceDisplayName: _identity,
  searchSourceUsable: _alwaysTrue,
);

bool _alwaysFalse(String _) => false;

VeneraMatchEntry _entry(
  String id, {
  VeneraMatchState state = VeneraMatchState.covered,
  String? baselineSourceKey = 'jm',
  String? baselineComicId = '100',
  String directoryName = '作品',
}) {
  return VeneraMatchEntry(
    rootPath: _root,
    entryId: id,
    directoryName: '$directoryName$id',
    baselineCovered: state != VeneraMatchState.uncovered,
    baselineSourceKey: baselineSourceKey,
    baselineComicId: baselineComicId,
    state: state,
    updatedAt: 0,
  );
}

VeneraMatchBatchReport _batchReport({
  int total = 2,
  int success = 1,
  int notFound = 1,
  int unsupported = 0,
  int failed = 0,
}) {
  return VeneraMatchBatchReport(
    total: total,
    success: success,
    notFound: notFound,
    unsupported: unsupported,
    failed: failed,
    cancelled: 0,
    cancelledByUser: false,
    results: const <VeneraMatchSingleResult>[],
  );
}

LocalFavoriteUpdateReport _updateReport({
  int total = 2,
  int updated = 1,
  int unchanged = 1,
  int unsupported = 0,
  int failed = 0,
  bool cancelled = false,
}) {
  return LocalFavoriteUpdateReport(
    total: total,
    updated: updated,
    unchanged: unchanged,
    unsupported: unsupported,
    failed: failed,
    cancelled: cancelled,
  );
}

/// 假匹配库：只实现页面用到的 [listEntries]（待匹配计数 / 预检都读它）。
class _FakeStore extends VeneraMatchStore {
  _FakeStore(this.entries) : super(dbPath: 'unused-fake-store.db');

  List<VeneraMatchEntry> entries;

  @override
  Future<List<VeneraMatchEntry>> listEntries({
    required String rootPath,
    VeneraMatchState? state,
  }) async {
    if (state == null) return List<VeneraMatchEntry>.of(entries);
    return entries.where((entry) => entry.state == state).toList();
  }
}

/// 假匹配执行器：按 [steps] 回调进度；[gate] 存在时在第一步后挂起（取消会放行）。
class _FakeMatchRunner extends VeneraMatchRunner {
  _FakeMatchRunner({
    required this.report,
    this.steps = const <VeneraMatchProgress>[],
    this.gate,
  });

  final VeneraMatchBatchReport report;
  final List<VeneraMatchProgress> steps;
  final Completer<void>? gate;

  bool cancelled = false;
  int runCalls = 0;
  int cancelCalls = 0;
  String? rootSeen;
  VeneraMatchBatchScope? scopeSeen;

  @override
  Future<VeneraMatchBatchReport> runBatch({
    required String rootPath,
    VeneraMatchBatchScope scope = VeneraMatchBatchScope.allUnmatched,
    void Function(VeneraMatchProgress progress)? onProgress,
  }) async {
    runCalls++;
    rootSeen = rootPath;
    scopeSeen = scope;
    if (steps.isNotEmpty) onProgress?.call(steps.first);
    final g = gate;
    if (g != null && !g.isCompleted) await g.future;
    for (final step in steps.skip(1)) {
      onProgress?.call(step);
    }
    if (cancelled) {
      return VeneraMatchBatchReport(
        total: report.total,
        success: report.success,
        notFound: report.notFound,
        unsupported: report.unsupported,
        failed: report.failed,
        cancelled: 1,
        cancelledByUser: true,
        results: report.results,
      );
    }
    return report;
  }

  @override
  void cancel() {
    cancelCalls++;
    cancelled = true;
    final g = gate;
    if (g != null && !g.isCompleted) g.complete();
  }
}

VeneraMatchProgress _progress(
  int completed,
  int total, {
  VeneraMatchStage stage = VeneraMatchStage.searching,
}) {
  return VeneraMatchProgress(
    completed: completed,
    total: total,
    stage: stage,
    activeSourceCount: 1,
    pendingTaskCount: total - completed,
  );
}

Widget _host(
  VeneraPostImportPage page, {
  double textScale = 1,
  List<bool?>? popResults,
}) {
  return MaterialApp(
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(textScale),
      ),
      child: child!,
    ),
    home: Builder(
      builder: (context) => Scaffold(
        body: Center(
          child: ElevatedButton(
            key: const ValueKey('open-post-import'),
            onPressed: () async {
              final result = await Navigator.of(context).push<bool>(
                MaterialPageRoute<bool>(builder: (_) => page),
              );
              popResults?.add(result);
            },
            child: const Text('打开进度页'),
          ),
        ),
      ),
    ),
  );
}

/// 打开页面（不能用 pumpAndSettle：运行中有无限进度动画）。多 pump 几次让
/// postFrame 的自动开跑、pending 读取、runner 的同步回调都跑完。
Future<void> _open(
  WidgetTester tester,
  VeneraPostImportPage page, {
  double textScale = 1,
  List<bool?>? popResults,
}) async {
  await tester.pumpWidget(
    _host(page, textScale: textScale, popResults: popResults),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('open-post-import')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 1));
  }
}

Future<void> _pumpFor(WidgetTester tester, {int times = 8}) async {
  for (var i = 0; i < times; i++) {
    await tester.pump(const Duration(milliseconds: 1));
  }
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  int max = 40,
}) async {
  for (var i = 0; i < max && !condition(); i++) {
    await tester.pump(const Duration(milliseconds: 1));
  }
  expect(condition(), isTrue, reason: '条件未在 $max 次 pump 内满足');
}

LinearProgressIndicator _bar(WidgetTester tester) =>
    tester.widget<LinearProgressIndicator>(
      find.byKey(const ValueKey('venera-post-import-overall-progress')),
    );

String _stageState(WidgetTester tester, String prefix) =>
    tester.widget<Text>(find.byKey(ValueKey('$prefix-state'))).data ?? '';

String _stageDetail(WidgetTester tester, String prefix) =>
    tester.widget<Text>(find.byKey(ValueKey('$prefix-detail'))).data ?? '';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('找到已下载清单夹：直接进进度页；合并进度条跨「更新信息」「匹配」推进',
      (tester) async {
    final updateGate = Completer<void>();
    final matchGate = Completer<void>();
    void Function(int completed, int total)? updateProgress;
    final updateFolders = <String>[];
    final store = _FakeStore(<VeneraMatchEntry>[
      _entry('u1', state: VeneraMatchState.uncovered),
    ]);
    final runner = _FakeMatchRunner(
      gate: matchGate,
      steps: <VeneraMatchProgress>[
        _progress(0, 1),
        _progress(1, 1, stage: VeneraMatchStage.fetchingDetails),
      ],
      report: _batchReport(total: 1, success: 1, notFound: 0),
    );
    final page = VeneraPostImportPage(
      rootPath: _root,
      outcome: VeneraDownloadListOutcome.matched,
      autoFolderName: _folder,
      store: store,
      precheckProbe: _noIssueProbe,
      matchRunner: runner,
      updateRunner: (
        String folder, {
        void Function(int completed, int total)? onProgress,
        bool Function()? isCancelled,
      }) async {
        updateFolders.add(folder);
        updateProgress = onProgress;
        onProgress?.call(0, 2);
        await updateGate.future;
        onProgress?.call(1, 2);
        onProgress?.call(2, 2);
        return _updateReport();
      },
    );

    await _open(tester, page);

    // 自动认领到「已下载清单」→ 不经过手选页，直接进度页。
    expect(
      find.byKey(const ValueKey('venera-post-import-pick-title')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('venera-post-import-title')), findsOneWidget);
    expect(
      find.text('已下载清单收藏夹：$_folder'),
      findsOneWidget,
    );
    expect(updateFolders, <String>[_folder], reason: '对已下载清单夹跑更新信息');

    // ── 更新信息进行中：合并分母 = 更新 2 条 + 待匹配 1 条 = 3 ──
    expect(_stageState(tester, 'venera-post-import-update-stage'), '进行中');
    expect(_stageState(tester, 'venera-post-import-match-stage'), '等待中');
    expect(_stageDetail(tester, 'venera-post-import-match-stage'),
        contains('等更新信息跑完'));
    expect(find.text('0 / 2 条'), findsOneWidget);
    expect(find.textContaining('总进度 0 / 3 条'), findsOneWidget);
    expect(_bar(tester).value, 0);

    // 更新 1 / 2：合并进度 1 / 3；匹配仍等待。
    updateProgress!(1, 2);
    await tester.pump();
    expect(find.text('1 / 2 条'), findsOneWidget);
    expect(find.textContaining('总进度 1 / 3 条'), findsOneWidget);
    expect(_bar(tester).value, closeTo(1 / 3, 0.001));
    expect(runner.runCalls, 0, reason: '更新信息没跑完前不动匹配');

    // 更新信息跑完（2 / 2）→ 进入匹配：仍只跑剩下的 1 条。
    updateGate.complete();
    await _pumpUntil(tester, () => runner.runCalls > 0);
    expect(updateFolders, <String>[_folder]);
    expect(runner.rootSeen, _root);
    expect(runner.scopeSeen, VeneraMatchBatchScope.allUnmatched);
    expect(_stageState(tester, 'venera-post-import-update-stage'), '已完成');
    expect(_stageState(tester, 'venera-post-import-match-stage'), '进行中');
    expect(_stageDetail(tester, 'venera-post-import-update-stage'),
        contains('成功 2 条'));
    // 匹配第一帧进度 0 / 1 → 合并进度 2 / 3。
    expect(find.text('0 / 1 条'), findsOneWidget);
    expect(find.textContaining('总进度 2 / 3 条'), findsOneWidget);
    expect(_bar(tester).value, closeTo(2 / 3, 0.001));

    // 匹配完成 1 / 1 → done：进度条 100%，两阶段都显示已完成。
    matchGate.complete();
    await _pumpUntil(
      tester,
      () =>
          find.byKey(const ValueKey('venera-post-import-finish')).evaluate().isNotEmpty,
    );
    expect(_stageState(tester, 'venera-post-import-update-stage'), '已完成');
    expect(_stageState(tester, 'venera-post-import-match-stage'), '已完成');
    expect(_bar(tester).value, 1);
    expect(find.text('更新信息与匹配完成'), findsOneWidget);
    expect(
      _stageDetail(tester, 'venera-post-import-match-stage'),
      contains('已匹配 1 条'),
    );
    final updateSummary = tester
        .widget<Text>(
          find.byKey(const ValueKey('venera-post-import-update-summary')),
        )
        .data;
    expect(updateSummary, startsWith('更新信息：成功 2 条'));
    expect(updateSummary, contains('已是最新 1'));
    final matchSummary = tester
        .widget<Text>(
          find.byKey(const ValueKey('venera-post-import-match-summary')),
        )
        .data;
    expect(matchSummary, '匹配：已匹配 1 条');
    expect(find.byKey(const ValueKey('venera-post-import-open-management')),
        findsOneWidget);
    expect(find.byKey(const ValueKey('venera-post-import-finish')),
        findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('更新信息已把全部条目同步为已匹配 → 跳过匹配阶段（runner 不调用）',
      (tester) async {
    final store = _FakeStore(<VeneraMatchEntry>[_entry('c1')]);
    final runner = _FakeMatchRunner(report: _batchReport());
    final page = VeneraPostImportPage(
      rootPath: _root,
      outcome: VeneraDownloadListOutcome.matched,
      autoFolderName: _folder,
      store: store,
      precheckProbe: _noIssueProbe,
      matchRunner: runner,
      updateRunner: (
        String folder, {
        void Function(int completed, int total)? onProgress,
        bool Function()? isCancelled,
      }) async {
        onProgress?.call(0, 1);
        // 更新信息成功 → 匹配队列那条同步成 matched（模拟 hook）。
        store.entries = <VeneraMatchEntry>[
          _entry('c1', state: VeneraMatchState.matched),
        ];
        onProgress?.call(1, 1);
        return _updateReport(total: 1, updated: 1, unchanged: 0);
      },
    );
    await _open(tester, page);
    await _pumpUntil(
      tester,
      () =>
          find.byKey(const ValueKey('venera-post-import-finish')).evaluate().isNotEmpty,
    );
    expect(runner.runCalls, 0, reason: '待匹配已为 0 → 不再跑匹配');
    expect(_stageState(tester, 'venera-post-import-update-stage'), '已完成');
    expect(_stageState(tester, 'venera-post-import-match-stage'), '已跳过');
    expect(_stageDetail(tester, 'venera-post-import-match-stage'),
        contains('没有待匹配的条目'));
    final matchSummary = tester
        .widget<Text>(
          find.byKey(const ValueKey('venera-post-import-match-summary')),
        )
        .data;
    expect(matchSummary, '匹配：没有待匹配的条目');
    expect(tester.takeException(), isNull);
  });

  testWidgets('没有已下载清单夹（outcome skipped）：跳过更新信息，直接匹配剩下的',
      (tester) async {
    final runner = _FakeMatchRunner(
      steps: <VeneraMatchProgress>[_progress(0, 1), _progress(1, 1)],
      report: _batchReport(total: 1, success: 1, notFound: 0),
    );
    var updateCalls = 0;
    final page = VeneraPostImportPage(
      rootPath: _root,
      outcome: VeneraDownloadListOutcome.skipped,
      folderOptions: const <VeneraDownloadListFolderOption>[],
      store: _FakeStore(<VeneraMatchEntry>[_entry('u1', state: VeneraMatchState.uncovered)]),
      precheckProbe: _noIssueProbe,
      matchRunner: runner,
      updateRunner: (
        String folder, {
        void Function(int completed, int total)? onProgress,
        bool Function()? isCancelled,
      }) async {
        updateCalls++;
        return _updateReport(total: 0, updated: 0, unchanged: 0);
      },
    );
    await _open(tester, page);
    await _pumpUntil(
      tester,
      () =>
          find.byKey(const ValueKey('venera-post-import-finish')).evaluate().isNotEmpty,
    );
    expect(updateCalls, 0, reason: '没有清单夹 → 不跑更新信息');
    expect(runner.runCalls, 1);
    expect(_stageState(tester, 'venera-post-import-update-stage'), '已跳过');
    expect(_stageDetail(tester, 'venera-post-import-update-stage'),
        contains('没有已下载清单收藏夹'));
    expect(_stageState(tester, 'venera-post-import-match-stage'), '已完成');
    final updateSummary = tester
        .widget<Text>(
          find.byKey(const ValueKey('venera-post-import-update-summary')),
        )
        .data;
    expect(updateSummary, contains('已跳过'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('missing 且没选过 → 先手选页；选定收藏夹写 prefs 并自动开跑',
      (tester) async {
    final updateGate = Completer<void>();
    final updateFolders = <String>[];
    final runner = _FakeMatchRunner(report: _batchReport());
    final page = VeneraPostImportPage(
      rootPath: _root,
      outcome: VeneraDownloadListOutcome.missing,
      folderOptions: const <VeneraDownloadListFolderOption>[
        VeneraDownloadListFolderOption(folderName: '普通收藏', entryCount: 1),
        VeneraDownloadListFolderOption(folderName: '我的下载备份', entryCount: 3),
      ],
      store: _FakeStore(const <VeneraMatchEntry>[]),
      precheckProbe: _noIssueProbe,
      matchRunner: runner,
      folderPicker: (
        BuildContext context, {
        required List<VeneraDownloadListFolderOption> options,
        String? currentFolderName,
        String? description,
      }) async {
        expect(options.map((o) => o.folderName), <String>['普通收藏', '我的下载备份']);
        expect(currentFolderName, isNull);
        expect(description, contains('已下载清单'));
        return options.last;
      },
      updateRunner: (
        String folder, {
        void Function(int completed, int total)? onProgress,
        bool Function()? isCancelled,
      }) async {
        updateFolders.add(folder);
        onProgress?.call(0, 1);
        await updateGate.future;
        onProgress?.call(1, 1);
        return _updateReport(total: 1, updated: 1, unchanged: 0);
      },
    );

    // 打开后停在「手选页」，不自动开跑（此时无无限动画，可以 pumpAndSettle）。
    await tester.pumpWidget(_host(page));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('open-post-import')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('venera-post-import-pick-title')),
        findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('venera-post-import-pick-hint'))).data,
      contains('没找到 PicaKeep-已下载 这个收藏夹'),
    );
    expect(find.text('手动选择收藏夹'), findsOneWidget);
    expect(find.text('跳过，直接匹配'), findsOneWidget);
    expect(updateFolders, isEmpty, reason: '手选前不跑更新信息');

    await tester.tap(find.byKey(const ValueKey('venera-post-import-pick-folder')));
    await _pumpFor(tester, times: 8);

    // 选定 = 写 prefs（与结果页同一套手动选择记录）+ 进入进度页自动开跑。
    final saved = await loadVeneraManualDownloadListSelection(rootPath: _root);
    expect(saved, isNotNull);
    expect(saved!.folderName, '我的下载备份');
    expect(saved.entryCount, 3);
    expect(saved.source, 'package');
    expect(updateFolders, <String>['我的下载备份']);
    expect(find.byKey(const ValueKey('venera-post-import-pick-title')),
        findsNothing);
    expect(find.byKey(const ValueKey('venera-post-import-title')), findsOneWidget);
    expect(find.text('已下载清单收藏夹：我的下载备份'), findsOneWidget);
    expect(_stageState(tester, 'venera-post-import-update-stage'), '进行中');

    updateGate.complete();
    await _pumpUntil(
      tester,
      () =>
          find.byKey(const ValueKey('venera-post-import-finish')).evaluate().isNotEmpty,
    );
    expect(_stageState(tester, 'venera-post-import-update-stage'), '已完成');
    expect(runner.runCalls, 0, reason: '没有待匹配条目');
    expect(tester.takeException(), isNull);
  });

  testWidgets('missing → 手选页点「跳过，直接匹配」：不写 prefs、更新信息跳过、匹配照跑',
      (tester) async {
    final runner = _FakeMatchRunner(
      report: _batchReport(total: 1, success: 1, notFound: 0),
      steps: <VeneraMatchProgress>[_progress(0, 1), _progress(1, 1)],
    );
    var updateCalls = 0;
    final page = VeneraPostImportPage(
      rootPath: _root,
      outcome: VeneraDownloadListOutcome.missing,
      folderOptions: const <VeneraDownloadListFolderOption>[
        VeneraDownloadListFolderOption(folderName: '我的下载备份', entryCount: 3),
      ],
      store: _FakeStore(<VeneraMatchEntry>[_entry('u1', state: VeneraMatchState.uncovered)]),
      precheckProbe: _noIssueProbe,
      matchRunner: runner,
      updateRunner: (
        String folder, {
        void Function(int completed, int total)? onProgress,
        bool Function()? isCancelled,
      }) async {
        updateCalls++;
        return _updateReport(total: 0, updated: 0, unchanged: 0);
      },
    );
    await tester.pumpWidget(_host(page));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('open-post-import')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('venera-post-import-pick-skip')));
    await _pumpFor(tester, times: 8);
    await _pumpUntil(
      tester,
      () =>
          find.byKey(const ValueKey('venera-post-import-finish')).evaluate().isNotEmpty,
    );
    expect(updateCalls, 0);
    expect(runner.runCalls, 1);
    expect(await loadVeneraManualDownloadListSelection(rootPath: _root), isNull,
        reason: '跳过不写手动选择');
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('venera-post-import-update-summary')))
          .data,
      contains('已跳过'),
    );
    expect(_stageState(tester, 'venera-post-import-match-stage'), '已完成');
    expect(tester.takeException(), isNull);
  });

  testWidgets('预检有问题 → 弹窗；点「跳过匹配」→ 不跑 match、结果说明跳过原因',
      (tester) async {
    final runner = _FakeMatchRunner(report: _batchReport());
    final page = VeneraPostImportPage(
      rootPath: _root,
      outcome: VeneraDownloadListOutcome.matched,
      autoFolderName: _folder,
      store: _FakeStore(<VeneraMatchEntry>[_entry('c1')]),
      precheckProbe: _unavailableProbe,
      matchRunner: runner,
      updateRunner: (
        String folder, {
        void Function(int completed, int total)? onProgress,
        bool Function()? isCancelled,
      }) async {
        return _updateReport(total: 0, updated: 0, unchanged: 0);
      },
    );
    await _open(tester, page);
    await _pumpUntil(
      tester,
      () =>
          find
              .byKey(const ValueKey('venera-post-import-precheck-dialog'))
              .evaluate()
              .isNotEmpty,
    );
    expect(find.text('匹配前预检'), findsOneWidget);
    expect(find.textContaining('有来源未启用或不可用'), findsOneWidget);
    expect(runner.runCalls, 0, reason: '预检未确认前不开跑匹配');

    await tester.tap(
      find.byKey(const ValueKey('venera-post-import-precheck-skip')),
    );
    await _pumpFor(tester, times: 10);
    expect(
      find.byKey(const ValueKey('venera-post-import-precheck-dialog')),
      findsNothing,
    );
    expect(runner.runCalls, 0);
    expect(_stageState(tester, 'venera-post-import-match-stage'), '已跳过');
    expect(_stageDetail(tester, 'venera-post-import-match-stage'),
        contains('匹配前预检未确认'));
    final matchSummary = tester
        .widget<Text>(
          find.byKey(const ValueKey('venera-post-import-match-summary')),
        )
        .data;
    expect(matchSummary, contains('匹配前预检未确认'));
    expect(
      find.byKey(const ValueKey('venera-post-import-finish')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('预检有问题 → 点「仍然匹配」→ 匹配照跑', (tester) async {
    final runner = _FakeMatchRunner(
      report: _batchReport(total: 1, success: 1, notFound: 0),
      steps: <VeneraMatchProgress>[_progress(0, 1), _progress(1, 1)],
    );
    final page = VeneraPostImportPage(
      rootPath: _root,
      outcome: VeneraDownloadListOutcome.matched,
      autoFolderName: _folder,
      store: _FakeStore(<VeneraMatchEntry>[_entry('c1')]),
      precheckProbe: _unavailableProbe,
      matchRunner: runner,
      updateRunner: (
        String folder, {
        void Function(int completed, int total)? onProgress,
        bool Function()? isCancelled,
      }) async {
        return _updateReport(total: 0, updated: 0, unchanged: 0);
      },
    );
    await _open(tester, page);
    await _pumpUntil(
      tester,
      () =>
          find
              .byKey(const ValueKey('venera-post-import-precheck-dialog'))
              .evaluate()
              .isNotEmpty,
    );
    await tester.tap(
      find.byKey(const ValueKey('venera-post-import-precheck-proceed')),
    );
    await _pumpFor(tester, times: 10);
    await _pumpUntil(
      tester,
      () =>
          find.byKey(const ValueKey('venera-post-import-finish')).evaluate().isNotEmpty,
    );
    expect(runner.runCalls, 1, reason: '用户选「仍然匹配」→ 照常匹配');
    expect(_stageState(tester, 'venera-post-import-match-stage'), '已完成');
    expect(tester.takeException(), isNull);
  });

  testWidgets('运行中点「取消」：更新信息收到 isCancelled → 结束并显示已取消，不跑匹配',
      (tester) async {
    final gate = Completer<void>();
    var cancelledSeen = false;
    final runner = _FakeMatchRunner(report: _batchReport());
    final page = VeneraPostImportPage(
      rootPath: _root,
      outcome: VeneraDownloadListOutcome.matched,
      autoFolderName: _folder,
      store: _FakeStore(<VeneraMatchEntry>[_entry('c1')]),
      precheckProbe: _noIssueProbe,
      matchRunner: runner,
      updateRunner: (
        String folder, {
        void Function(int completed, int total)? onProgress,
        bool Function()? isCancelled,
      }) async {
        onProgress?.call(0, 1);
        await gate.future;
        cancelledSeen = isCancelled?.call() ?? false;
        return _updateReport(
          total: 1,
          updated: 0,
          unchanged: 0,
          cancelled: cancelledSeen,
        );
      },
    );
    await _open(tester, page);
    expect(_stageState(tester, 'venera-post-import-update-stage'), '进行中');
    await tester.tap(find.byKey(const ValueKey('venera-post-import-cancel')));
    await tester.pump();
    // 取消后按钮改成「正在取消…」并禁用，避免重复点。
    final cancelButton = tester.widget<OutlinedButton>(
      find.byKey(const ValueKey('venera-post-import-cancel')),
    );
    expect(cancelButton.onPressed, isNull);
    expect(find.text('正在取消…'), findsOneWidget);

    gate.complete();
    await _pumpUntil(
      tester,
      () =>
          find.byKey(const ValueKey('venera-post-import-finish')).evaluate().isNotEmpty,
    );
    expect(cancelledSeen, isTrue, reason: '更新信息循环通过 isCancelled 看到取消');
    expect(runner.runCalls, 0, reason: '取消后不再跑匹配');
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('venera-post-import-title')))
          .data,
      '已取消',
    );
    expect(_stageState(tester, 'venera-post-import-update-stage'), '已取消');
    expect(_stageDetail(tester, 'venera-post-import-update-stage'),
        contains('已取消'));
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('venera-post-import-update-summary')))
          .data,
      contains('已取消'),
    );
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('venera-post-import-match-summary')))
          .data,
      contains('未完成'),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('匹配阶段取消：runner.cancel() 被调用 → 显示匹配已取消（已匹配保留）',
      (tester) async {
    final gate = Completer<void>();
    final runner = _FakeMatchRunner(
      gate: gate,
      steps: <VeneraMatchProgress>[_progress(0, 2)],
      report: _batchReport(total: 2, success: 1, notFound: 0),
    );
    final page = VeneraPostImportPage(
      rootPath: _root,
      outcome: VeneraDownloadListOutcome.matched,
      autoFolderName: _folder,
      store: _FakeStore(<VeneraMatchEntry>[
        _entry('c1'),
        _entry('c2'),
      ]),
      precheckProbe: _noIssueProbe,
      matchRunner: runner,
      updateRunner: (
        String folder, {
        void Function(int completed, int total)? onProgress,
        bool Function()? isCancelled,
      }) async {
        return _updateReport(total: 0, updated: 0, unchanged: 0);
      },
    );
    await _open(tester, page);
    await _pumpUntil(tester, () => runner.runCalls > 0);
    expect(_stageState(tester, 'venera-post-import-match-stage'), '进行中');
    await tester.tap(find.byKey(const ValueKey('venera-post-import-cancel')));
    await _pumpFor(tester, times: 8);
    expect(runner.cancelCalls, 1, reason: '匹配阶段取消要调 runner.cancel()');
    await _pumpUntil(
      tester,
      () =>
          find.byKey(const ValueKey('venera-post-import-finish')).evaluate().isNotEmpty,
    );
    expect(_stageState(tester, 'venera-post-import-match-stage'), '已取消');
    expect(_stageDetail(tester, 'venera-post-import-match-stage'),
        contains('已匹配 1 条'));
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('venera-post-import-title')))
          .data,
      '已取消',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('结束页：去 venera 导入管理入口可打开并返回；「完成」pop(true)',
      (tester) async {
    final popResults = <bool?>[];
    final runner = _FakeMatchRunner(
      report: _batchReport(total: 1, success: 1, notFound: 0),
      steps: <VeneraMatchProgress>[_progress(0, 1), _progress(1, 1)],
    );
    final page = VeneraPostImportPage(
      rootPath: _root,
      outcome: VeneraDownloadListOutcome.matched,
      autoFolderName: _folder,
      store: _FakeStore(<VeneraMatchEntry>[_entry('c1')]),
      precheckProbe: _noIssueProbe,
      matchRunner: runner,
      updateRunner: (
        String folder, {
        void Function(int completed, int total)? onProgress,
        bool Function()? isCancelled,
      }) async {
        return _updateReport(total: 0, updated: 0, unchanged: 0);
      },
      matchManagementPageBuilder: (context) => Scaffold(
        key: const ValueKey('test-post-import-management'),
        body: Center(
          child: ElevatedButton(
            key: const ValueKey('test-post-import-management-close'),
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('管理页返回'),
          ),
        ),
      ),
    );
    await _open(tester, page, popResults: popResults);
    await _pumpUntil(
      tester,
      () =>
          find.byKey(const ValueKey('venera-post-import-finish')).evaluate().isNotEmpty,
    );
    await tester.tap(
      find.byKey(const ValueKey('venera-post-import-open-management')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('test-post-import-management')),
        findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('test-post-import-management-close')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('venera-post-import-finish')),
        findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('venera-post-import-finish')));
    await tester.pumpAndSettle();
    expect(popResults, <bool?>[true], reason: '「完成」pop(true)：导入页据此关闭自身');
    expect(find.byKey(const ValueKey('open-post-import')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手选页「返回」pop(false)：不选夹、不跑更新信息', (tester) async {
    final popResults = <bool?>[];
    final runner = _FakeMatchRunner(report: _batchReport());
    var updateCalls = 0;
    final page = VeneraPostImportPage(
      rootPath: _root,
      outcome: VeneraDownloadListOutcome.missing,
      folderOptions: const <VeneraDownloadListFolderOption>[
        VeneraDownloadListFolderOption(folderName: '我的下载备份', entryCount: 3),
      ],
      store: _FakeStore(const <VeneraMatchEntry>[]),
      precheckProbe: _noIssueProbe,
      matchRunner: runner,
      updateRunner: (
        String folder, {
        void Function(int completed, int total)? onProgress,
        bool Function()? isCancelled,
      }) async {
        updateCalls++;
        return _updateReport(total: 0, updated: 0, unchanged: 0);
      },
    );
    await tester.pumpWidget(_host(page, popResults: popResults));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('open-post-import')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('venera-post-import-pick-back')));
    await tester.pumpAndSettle();
    expect(popResults, <bool?>[false]);
    expect(updateCalls, 0);
    expect(runner.runCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('360dp + 1.8 倍字号：手选页 / 进度页 / 结果页都不溢出', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final runner = _FakeMatchRunner(
      report: _batchReport(total: 2, success: 1, notFound: 1),
      steps: <VeneraMatchProgress>[_progress(0, 2), _progress(2, 2)],
    );
    final page = VeneraPostImportPage(
      rootPath: _root,
      outcome: VeneraDownloadListOutcome.matched,
      autoFolderName: _folder,
      store: _FakeStore(<VeneraMatchEntry>[
        _entry('c1'),
        _entry('u1', state: VeneraMatchState.uncovered),
      ]),
      precheckProbe: _noIssueProbe,
      matchRunner: runner,
      updateRunner: (
        String folder, {
        void Function(int completed, int total)? onProgress,
        bool Function()? isCancelled,
      }) async {
        onProgress?.call(0, 3);
        onProgress?.call(3, 3);
        return _updateReport(total: 3, updated: 2, unchanged: 1, failed: 0);
      },
    );
    await _open(tester, page, textScale: 1.8);
    expect(tester.takeException(), isNull);
    await _pumpUntil(
      tester,
      () =>
          find.byKey(const ValueKey('venera-post-import-finish')).evaluate().isNotEmpty,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
