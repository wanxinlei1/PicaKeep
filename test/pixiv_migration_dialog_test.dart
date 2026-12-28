/// A6：Pixiv 旧内容归位对话框（`PixivMigrationDialog`）的 widget 测试。
///
/// ## 为什么这个文件必须存在
///
/// 066 的前置事实：`download_settings.dart` 在全 `test/` 里**零命中** ——
/// 6 处进度条接入点里只有这一处改错了没人会发现。所以本轮把它提升为公开类
/// 并加一个可注入的 runner，用 widget 测试把"进度条真的接进去了"钉住。
///
/// ## 为什么不用 `pumpAndSettle` 测初始态
///
/// `_total == 0` 时进度条走**不确定态**（`value == null`），那是无限动画，
/// 与 `pumpAndSettle` 天然互斥（会 10s 超时，报 "pumpAndSettle timed out"，
/// 看不出是组件 bug）。这里用 `pump(Duration)` 逐帧推进。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/progress_bar.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_download_migration.dart';
import 'package:picakeep/pages/settings/settings_page.dart';

/// 造一个结果；`failedIds` 与 `failures` 可以有不同长度（模拟外层 catch 那种
/// 没有对应条目的失败）。
PixivMigrationResult _result({
  int moved = 0,
  int skipped = 0,
  List<String> failures = const <String>[],
  List<String> failedIds = const <String>[],
}) {
  return PixivMigrationResult(
    movedEntries: moved,
    skippedEntries: skipped,
    failures: failures,
    failedIds: failedIds,
  );
}

/// 挂一个直接显示对话框的宿主（不经过 `showDialog`，测试更稳）。
Widget _host(Widget dialog) => MaterialApp(
      home: MediaQuery(
        // 减动效：把不确定态压成静态半格，避免任何 pumpAndSettle 被无限动画毒化。
        // 但"初始态 value == null"这条断言**必须**在减动效下也成立，
        // 所以这个开关不影响要测的东西。
        data: const MediaQueryData(
          size: Size(400, 800),
          disableAnimations: true,
        ),
        child: Scaffold(body: Center(child: dialog)),
      ),
    );

void main() {
  testWidgets('初始 _total == 0：进度条存在且 value 为 null（不确定态）',
      (tester) async {
    final gate = Completer<PixivMigrationResult>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete(_result());
    });
    await tester.pumpWidget(_host(PixivMigrationDialog(
      from: 'a',
      to: 'b',
      runner: ({
        String? from,
        String? to,
        Set<String>? onlyEntryIds,
        void Function(int current, int total, String label)? onProgress,
      }) =>
          gate.future,
    )));
    await tester.pump();

    final bar = tester.widget<PkProgressBar>(find.byType(PkProgressBar));
    expect(bar.value, isNull,
        reason: '还没收到任何 onProgress，总数为 0 → 不确定态，不能画假百分比');
    expect(find.text('0 / 0'), findsNothing); // 122：不再显示条目计数
    expect(find.text('正在迁移 Pixiv 下载'), findsOneWidget);
    // 注意：这里**没有** pumpAndSettle（null 分支是无限动画）。
  });

  testWidgets('注入 runner 的 onProgress 能把 _total 从 0 推到 >0，进入进行态',
      (tester) async {
    final gate = Completer<PixivMigrationResult>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete(_result());
    });
    late void Function(int, int, String) progress;
    await tester.pumpWidget(_host(PixivMigrationDialog(
      from: 'a',
      to: 'b',
      runner: ({
        String? from,
        String? to,
        Set<String>? onlyEntryIds,
        void Function(int current, int total, String label)? onProgress,
      }) {
        progress = onProgress!;
        return gate.future;
      },
    )));
    await tester.pump();

    // 先推到"第 1 条 / 共 3 条"，稳定停在进行态再断言。
    progress(1, 3, '作品A');
    await tester.pump();

    final bar = tester.widget<PkProgressBar>(find.byType(PkProgressBar));
    expect(bar.value, isNotNull, reason: '_total > 0 后必须是确定态');
    expect(bar.value, moreOrLessEquals(1 / 3, epsilon: 1e-9));
    expect(find.text('1 / 3'), findsNothing); // 122：不再显示条目计数
    expect(find.text('作品A'), findsNothing); // 125：条目名行已移除

    progress(3, 3, '作品C');
    await tester.pump();
    expect(
      tester.widget<PkProgressBar>(find.byType(PkProgressBar)).value,
      moreOrLessEquals(1, epsilon: 1e-9),
    );

    gate.complete(_result(moved: 3));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('迁移完成'), findsOneWidget);
    expect(find.textContaining('已移动 3 项，跳过 0 项'), findsOneWidget);
    // 完成态没有失败项 → 不出现「重试失败项」。
    expect(find.text('重试失败项'), findsNothing);
  });

  testWidgets('failures 非空但 failedIds 为空：不出现「重试失败项」，对话框仍可关闭',
      (tester) async {
    // 模拟外层 catch：整库级异常，没有对应条目。
    await tester.pumpWidget(_host(PixivMigrationDialog(
      from: 'a',
      to: 'b',
      runner: ({
        String? from,
        String? to,
        Set<String>? onlyEntryIds,
        void Function(int current, int total, String label)? onProgress,
      }) async =>
          _result(failures: const <String>['迁移失败：database is locked']),
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('迁移完成'), findsOneWidget);
    expect(find.textContaining('迁移失败：database is locked'), findsOneWidget);
    expect(find.text('重试失败项'), findsNothing,
        reason: '按 failedIds 判而不按 failures：否则会出现"点了重试却一条都不搬"的空按钮');
    expect(find.text('完成'), findsOneWidget, reason: '完成态必须可关闭');
    expect(find.byType(PopScope), findsWidgets);
  });

  testWidgets('failedIds 非空：出现「重试失败项」，点击后清状态并只带这些 id 重跑',
      (tester) async {
    final rounds = <Set<String>?>[];
    final second = Completer<PixivMigrationResult>();
    addTearDown(() {
      if (!second.isCompleted) {
        second.complete(_result(moved: 1));
      }
    });
    await tester.pumpWidget(_host(PixivMigrationDialog(
      from: 'a',
      to: 'b',
      runner: ({
        String? from,
        String? to,
        Set<String>? onlyEntryIds,
        void Function(int current, int total, String label)? onProgress,
      }) {
        rounds.add(onlyEntryIds);
        if (rounds.length == 1) {
          return Future<PixivMigrationResult>.value(_result(
            moved: 2,
            failures: const <String>['作品C：磁盘已满'],
            failedIds: const <String>['pixiv3'],
          ));
        }
        onProgress?.call(1, 1, '作品C');
        return second.future;
      },
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('重试失败项'), findsOneWidget);
    expect(rounds, <Set<String>?>[null], reason: '首轮不带 onlyEntryIds');

    await tester.tap(find.text('重试失败项'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(rounds, hasLength(2));
    expect(rounds[1], <String>{'pixiv3'}, reason: '只重试失败的那些 id');

    second.complete(_result(moved: 1));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // 重试态文案分流 + 首轮结果另起一行保留。
    expect(find.textContaining('本次重试：搬移 1 项'), findsOneWidget);
    expect(find.textContaining('首轮：已移动 2 项'), findsOneWidget);
  });

  testWidgets('重试态下再失败：新的 failedIds 带出来，可继续重试',
      (tester) async {
    var round = 0;
    await tester.pumpWidget(_host(PixivMigrationDialog(
      from: 'a',
      to: 'b',
      runner: ({
        String? from,
        String? to,
        Set<String>? onlyEntryIds,
        void Function(int current, int total, String label)? onProgress,
      }) async {
        round++;
        return _result(
          failures: const <String>['作品C：磁盘已满'],
          failedIds: const <String>['pixiv3'],
        );
      },
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('重试失败项'), findsOneWidget);

    await tester.tap(find.text('重试失败项'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(round, 2);
    expect(find.text('重试失败项'), findsOneWidget,
        reason: '重试后仍失败 → 新的 failedIds 自然带出，可再次重试');
  });

  // must-fix 1：`_retryFailed` 的**空集合防御分支**。
  //
  // 这条分支在 UI 上点不到 —— 按钮渲染条件是 `failedIds.isNotEmpty`，而走到
  // 空集合的前提正是 `failedIds` 为空。但它保护的是最危险的一种状态：
  // 若在判空之前就清 `_result`，对话框会永远停在进行态，而
  // `PopScope(canPop: _result != null)` 又把返回键锁死，用户只能杀进程。
  // 所以必须用 `@visibleForTesting` 直调把它钉住。
  testWidgets('直调 _retryFailed（failedIds 为空）：只设提示、不清 _result、仍可关闭',
      (tester) async {
    var runnerCalls = 0;
    await tester.pumpWidget(_host(PixivMigrationDialog(
      from: 'a',
      to: 'b',
      runner: ({
        String? from,
        String? to,
        Set<String>? onlyEntryIds,
        void Function(int current, int total, String label)? onProgress,
      }) async {
        runnerCalls++;
        // failures 非空但 failedIds 为空：外层 catch 那种没有条目的失败。
        return _result(failures: const <String>['迁移失败：database is locked']);
      },
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // 前置：完成态、无重试按钮（按 failedIds 判）。
    expect(find.text('迁移完成'), findsOneWidget);
    expect(find.text('重试失败项'), findsNothing);
    expect(runnerCalls, 1);

    // 直调防御分支：UI 点不到，只能这样覆盖。
    final state = tester.state<PixivMigrationDialogState>(
      find.byType(PixivMigrationDialog),
    );
    state.retryFailedForTesting();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // ① 只设提示，提示渲染在结果摘要下方；
    expect(find.text('没有可重试的条目'), findsOneWidget);
    // ② `_result` 未被清空 —— 仍停在完成态，而不是退回进度态；
    expect(find.text('迁移完成'), findsOneWidget,
        reason: '不清 _result，否则会退回"正在迁移"的进度态且永不结束');
    expect(find.text('正在迁移 Pixiv 下载'), findsNothing);
    // ③ 没有发起第二轮（空集合不该触发 runner）；
    expect(runnerCalls, 1, reason: '空集合不得触发重跑');
    // ④ 对话框仍可关闭（`PopScope(canPop: _result != null)` 未锁死）。
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.byType(PixivMigrationDialog), findsNothing,
        reason: '完成态必须能正常关闭，不能出现"返回键锁死"');
  });

  // should 项：注入的 runner 抛异常时，对话框必须落到完成态（不吞异常、
  // 也不停在进行态）。真实实现在最外层 catch 里已把异常折成 failures，
  // 但注入 runner 的场景不会 —— 若这里不兜，进度态永不结束 + 返回键锁死。
  testWidgets('注入 runner 抛异常：转成整体失败记录，落到可关闭的完成态',
      (tester) async {
    await tester.pumpWidget(_host(PixivMigrationDialog(
      from: 'a',
      to: 'b',
      runner: ({
        String? from,
        String? to,
        Set<String>? onlyEntryIds,
        void Function(int current, int total, String label)? onProgress,
      }) async {
        throw StateError('runner 炸了');
      },
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('迁移完成'), findsOneWidget,
        reason: '异常必须落到完成态，不能永远停在进行态');
    expect(find.textContaining('迁移失败：'), findsOneWidget);
    expect(find.textContaining('runner 炸了'), findsOneWidget,
        reason: '异常文案要可见，不得吞掉');
    // failedIds 为空 → 不出现重试按钮（这种失败没有可重试的条目）。
    expect(find.text('重试失败项'), findsNothing);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.byType(PixivMigrationDialog), findsNothing);
  });

  // 077 §0.5：重试不能第二次 await 已失败的旧 task。
  testWidgets('注入 task 首轮失败：点重试后 runner 调用 +1，不复用旧 task',
      (tester) async {
    var runnerCalls = 0;
    final task = Future<PixivMigrationResult>.value(_result(
      failures: const <String>['作品C：磁盘已满'],
      failedIds: const <String>['pixiv3'],
    ));
    await tester.pumpWidget(_host(PixivMigrationDialog(
      from: 'a',
      to: 'b',
      task: task,
      runner: ({
        String? from,
        String? to,
        Set<String>? onlyEntryIds,
        void Function(int current, int total, String label)? onProgress,
      }) async {
        runnerCalls++;
        return _result(moved: 1);
      },
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('重试失败项'), findsOneWidget);
    await tester.tap(find.text('重试失败项'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(runnerCalls, 1, reason: '重试必须走 runner 新建 future，而不是旧 task');
    expect(find.textContaining('本次重试：搬移 1 项'), findsOneWidget);
  });

  testWidgets('注入 task 成功：设置 _result、解除 PopScope、可关闭', (tester) async {
    final task = Future<PixivMigrationResult>.value(_result(moved: 2));
    await tester.pumpWidget(_host(PixivMigrationDialog(
      from: 'a',
      to: 'b',
      task: task,
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('迁移完成'), findsOneWidget);
    expect(find.textContaining('已移动 2 项'), findsOneWidget);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.byType(PixivMigrationDialog), findsNothing);
  });

  // 077 复查 must-fix 1：`task` 注入路径没有 onProgress，进度只能来自任务壳；
  // 必须订阅，否则阶段/百分比/字节停在第一帧。
  testWidgets('task 注入运行中：壳 report 后对话框百分比/阶段/字节同步变化',
      (tester) async {
    final gate = Completer<PixivMigrationResult>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete(_result());
    });
    final controller = MigrationTaskController.instance;
    final handle = controller.begin(
      kind: 'pixiv_legacy_move',
      total: 4,
    );
    addTearDown(() {
      if (controller.isRunning) controller.finish(handle.id);
    });

    await tester.pumpWidget(_host(PixivMigrationDialog(
      from: 'a',
      to: 'b',
      task: gate.future,
    )));
    await tester.pump();
    expect(find.text('正在归位旧内容'), findsOneWidget);

    handle.report(
      stage: 'moving',
      completed: 2,
      total: 4,
      currentEntry: '作品B',
      processedBytes: 512,
      totalBytes: 1024,
      overallFraction: 0.5,
    );
    await tester.pump();

    expect(find.text('50%'), findsOneWidget);
    expect(find.text('2 / 4'), findsNothing); // 122：不再显示条目计数
    expect(find.text('512 B / 1.0 KB'), findsOneWidget);
    expect(find.text('作品B'), findsNothing); // 125：条目名行已移除
    expect(
      tester.widget<PkProgressBar>(find.byType(PkProgressBar)).value,
      closeTo(0.5, 1e-9),
    );

    handle.report(
      stage: 'scanning',
      completed: 2,
      total: 4,
      processedBytes: 512,
      totalBytes: 1024,
      overallFraction: 0.75,
    );
    await tester.pump();
    expect(find.text('正在统计大小'), findsOneWidget);
    expect(find.text('75%'), findsOneWidget);
  });
}
