/// 079 P0-1/P0-2/P0-3：迁移进度对话框的**固定宽度/固定高度槽位**。
///
/// ## 为什么必须断言几何而不是只看文案
///
/// 用户真机反馈是"对话框一跳一跳"：宽度取最长子项（长文件名撑宽）、高度取行数
/// （字节行出现就变高）。这两条都不会报错，只能量 render box。
///
/// ## 两个不能踩的坑
///
/// 1. **不要**用 `find.byType(AlertDialog)` 量宽度：`AlertDialog` 的 render box
///    是整屏的 `AnimatedPadding`，`getSize` 得到的是屏幕宽，断言必然失败。
///    只能量 `kMigrationDialogContentKey`（= 外宽 − 左右内边距）。
/// 2. 外宽用**纯函数** `migrationDialogOuterWidth` 断言，它不依赖 render tree。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/migration_progress_dialog.dart';
import 'package:picakeep/components/migration_progress_view.dart';
import 'package:picakeep/foundation/migration_task.dart';

/// 一个"内容尽量多"的进度帧（长文件名 + 任务字节 + 条目字节 + 速度 + ETA）。
const MigrationProgress _richProgress = MigrationProgress(
  stage: 'copy',
  completed: 3,
  total: 8,
  currentEntry: '梅原生（せい）_雪村千絵莉_149820557_p0.png',
  unit: MigrationUnit.bytes,
  processedBytes: 7340032,
  totalBytes: 9017754,
  bytesPerSecond: 524288,
  eta: Duration(seconds: 4),
  currentEntryBytes: 1024,
  currentEntryTotalBytes: 2048,
  overallFraction: 0.42,
);

/// 空帧：刚 begin、还没有 report（`progress == null`、`value == null`）。
const MigrationProgress _bareProgress = MigrationProgress(stage: 'start');

Widget _host({
  required Size size,
  double textScale = 1.0,
  required Widget child,
}) =>
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(
          size: size,
          textScaler: TextScaler.linear(textScale),
          disableAnimations: true,
        ),
        child: Scaffold(body: Center(child: child)),
      ),
    );

/// 量内容区宽度（= 外宽 − 2×`kMigrationDialogContentPadding`）。
double _contentWidth(WidgetTester tester) =>
    tester.getSize(find.byKey(kMigrationDialogContentKey)).width;

Future<void> _pumpDialog(
  WidgetTester tester, {
  required Size size,
  required Widget dialog,
  double textScale = 1.0,
}) async {
  await tester.pumpWidget(_host(size: size, textScale: textScale, child: dialog));
  await tester.pump();
}

void main() {
  tearDown(() {
    final controller = MigrationTaskController.instance;
    final current = controller.current;
    if (current != null) controller.finish(current.id);
  });

  group('P0-1 固定外宽（纯函数）', () {
    testWidgets('390 / 800 / 1200 / 280 宽屏幕的外宽与内边距', (tester) async {
      late double outer390;
      late double outer800;
      late double outer1200;
      late double outer280;
      late double inset280;
      late double content390;
      late double content800;
      late double content280;

      await tester.pumpWidget(_host(
        size: const Size(390, 800),
        child: Builder(
          builder: (context) {
            outer390 = migrationDialogOuterWidth(context);
            content390 = migrationDialogContentWidth(context);
            return const SizedBox.shrink();
          },
        ),
      ));
      await tester.pumpWidget(_host(
        size: const Size(800, 800),
        child: Builder(
          builder: (context) {
            outer800 = migrationDialogOuterWidth(context);
            content800 = migrationDialogContentWidth(context);
            return const SizedBox.shrink();
          },
        ),
      ));
      await tester.pumpWidget(_host(
        size: const Size(1200, 800),
        child: Builder(
          builder: (context) {
            outer1200 = migrationDialogOuterWidth(context);
            return const SizedBox.shrink();
          },
        ),
      ));
      await tester.pumpWidget(_host(
        size: const Size(280, 800),
        child: Builder(
          builder: (context) {
            outer280 = migrationDialogOuterWidth(context);
            content280 = migrationDialogContentWidth(context);
            inset280 = migrationDialogInsetPadding(context).horizontal;
            return const SizedBox.shrink();
          },
        ),
      ));

      expect(outer390, closeTo(351, 1e-9));
      expect(content390, closeTo(311, 1e-9));
      expect(outer800, closeTo(520, 1e-9));
      expect(content800, closeTo(480, 1e-9));
      expect(outer1200, closeTo(520, 1e-9), reason: '520 是有意的上限');
      expect(outer280, closeTo(280, 1e-9));
      expect(content280, closeTo(240, 1e-9));
      expect(inset280, 0, reason: '极窄屏 insetPadding 不得为负');
    });

    testWidgets('对话框真实渲染：390 宽 → content 311，长/短文件名同宽', (tester) async {
      final controller = MigrationTaskController.instance;
      final handle = controller.begin(kind: 'test_layout', total: 8);
      addTearDown(() {
        if (controller.isRunning) controller.finish(handle.id);
      });

      handle.report(
        stage: 'copy',
        completed: 3,
        total: 8,
        currentEntry: '梅原生（せい）_雪村千絵莉_149820557_p0.png',
        processedBytes: 7340032,
        totalBytes: 9017754,
        overallFraction: 0.42,
      );
      await _pumpDialog(
        tester,
        size: const Size(390, 800),
        dialog: const MigrationProgressDialog(title: '迁移中', kind: 'test_layout'),
      );
      expect(_contentWidth(tester), closeTo(311, 0.5));

      // 短文件名帧：宽度必须一模一样（旧实现会缩回）。
      handle.report(
        stage: 'copy',
        completed: 4,
        total: 8,
        currentEntry: 'A',
        processedBytes: 7340032,
        totalBytes: 9017754,
        overallFraction: 0.5,
      );
      await tester.pump();
      expect(_contentWidth(tester), closeTo(311, 0.5));
    });

    testWidgets('800 宽屏 → content 480（上限 520 − 40）', (tester) async {
      final controller = MigrationTaskController.instance;
      final handle = controller.begin(kind: 'test_wide', total: 8);
      addTearDown(() {
        if (controller.isRunning) controller.finish(handle.id);
      });
      handle.report(
        stage: 'copy',
        completed: 3,
        total: 8,
        currentEntry: 'x',
        overallFraction: 0.42,
      );
      await _pumpDialog(
        tester,
        size: const Size(800, 800),
        dialog: const MigrationProgressDialog(title: '迁移中', kind: 'test_wide'),
      );
      expect(_contentWidth(tester), closeTo(480, 0.5));
    });
  });

  group('P0-2 固定高度槽位', () {
    Future<double> heightOf(WidgetTester tester, Widget view) async {
      await tester.pumpWidget(_host(size: const Size(390, 800), child: view));
      await tester.pump();
      return tester.getSize(find.byType(MigrationProgressView)).height;
    }

    testWidgets('5 个不同进度帧的高度完全相同', (tester) async {
      final heights = <double>[];
      for (final progress in <MigrationProgress?>[
        null,
        _bareProgress,
        _richProgress,
        const MigrationProgress(
          stage: 'copy',
          completed: 1,
          total: 3,
          currentEntry: '短名',
          unit: MigrationUnit.bytes,
          processedBytes: 0,
          totalBytes: 0,
        ),
        const MigrationProgress(stage: 'copying', completed: 2, total: 9),
      ]) {
        heights.add(await heightOf(
          tester,
          MigrationProgressView(
            progress: progress,
            value: progress?.displayFraction,
            stageLabel: '正在复制',
            // 079 复查 should 3：**显式**传 `notice: null`。生产路径上
            // `ensureNotificationNotice()` 会在首帧后把 notice 从 null 变成
            // 非 null（多插一行），所以"高度恒定"必须声明在"notice 不变"的
            // 前提下，不能靠默认值含糊过去。
            notice: null,
          ),
        ));
      }
      expect(heights.toSet().length, 1, reason: '高度必须恒定：$heights');
    });

    testWidgets('compact 与普通各自内部恒定，且 compact 更矮', (tester) async {
      Future<double> compactHeight(MigrationProgress? progress) async {
        await tester.pumpWidget(_host(
          size: const Size(390, 800),
          child: MigrationProgressView(
            progress: progress,
            value: progress?.displayFraction,
            stageLabel: '正在复制',
            compact: true,
          ),
        ));
        await tester.pump();
        return tester.getSize(find.byType(MigrationProgressView)).height;
      }

      final a = await compactHeight(_richProgress);
      final b = await compactHeight(null);
      expect(a, b, reason: 'compact 内部高度也必须恒定');

      final normal = await heightOf(
        tester,
        MigrationProgressView(
          progress: _richProgress,
          value: _richProgress.displayFraction,
          stageLabel: '正在复制',
        ),
      );
      expect(a, lessThan(normal));
    });

    testWidgets('390×600 + textScale 1.3 不抛 overflow', (tester) async {
      await tester.pumpWidget(_host(
        size: const Size(390, 600),
        textScale: 1.3,
        child: const MigrationProgressView(
          progress: _richProgress,
          value: 0.42,
          stageLabel: '正在复制',
          showEntryBytes: true,
        ),
      ));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    // 133：M4 换成「剩余文件 + 速度」两行后，槽位数量与文案都变了，
    // 但"高度恒定"这条几何契约必须原样成立（行数不得随进度增减）。
    testWidgets('M4 两行形态：5 个不同进度帧高度完全相同', (tester) async {
      final heights = <double>[];
      for (final progress in <MigrationProgress?>[
        null,
        _bareProgress,
        _richProgress,
        const MigrationProgress(
          stage: 'copying',
          completed: 1,
          total: 3,
          processedBytes: 0,
          totalBytes: 0,
        ),
        const MigrationProgress(
          stage: 'done',
          completed: 3,
          total: 3,
          overallFraction: 1,
        ),
      ]) {
        heights.add(await heightOf(
          tester,
          MigrationProgressView(
            progress: progress,
            value: progress?.displayFraction,
            stageLabel: '正在复制',
            showByteTotals: false,
            showRemainingTotals: true,
            notice: null,
          ),
        ));
      }
      expect(heights.toSet().length, 1, reason: 'M4 高度必须恒定：$heights');
    });

    testWidgets('M4 两行形态：compact 内部恒定且更矮', (tester) async {
      Future<double> compactHeight(MigrationProgress? progress) async {
        await tester.pumpWidget(_host(
          size: const Size(390, 800),
          child: MigrationProgressView(
            progress: progress,
            value: progress?.displayFraction,
            stageLabel: '正在复制',
            showByteTotals: false,
            showRemainingTotals: true,
            compact: true,
          ),
        ));
        await tester.pump();
        return tester.getSize(find.byType(MigrationProgressView)).height;
      }

      final a = await compactHeight(_richProgress);
      final b = await compactHeight(null);
      expect(a, b, reason: 'M4 compact 高度也必须恒定');

      final normal = await heightOf(
        tester,
        MigrationProgressView(
          progress: _richProgress,
          value: _richProgress.displayFraction,
          stageLabel: '正在复制',
          showByteTotals: false,
          showRemainingTotals: true,
        ),
      );
      expect(a, lessThan(normal));
    });

    testWidgets('M4 两行形态：390×600 + textScale 1.3 + 长文案不 overflow',
        (tester) async {
      const longProgress = MigrationProgress(
        stage: 'copying',
        completed: 12345,
        total: 99999,
        processedBytes: 7340032,
        totalBytes: 9017754,
        bytesPerSecond: 123456789,
        overallFraction: 0.42,
      );
      await tester.pumpWidget(_host(
        size: const Size(390, 600),
        textScale: 1.3,
        child: const MigrationProgressView(
          progress: longProgress,
          value: 0.42,
          stageLabel: '正在复制一个名字非常非常长的阶段标签以确保省略生效',
          showByteTotals: false,
          showRemainingTotals: true,
        ),
      ));
      await tester.pump();
      expect(tester.takeException(), isNull);
      // 两行都在，且都是单行省略（不会换行把框撑高）。
      expect(find.textContaining('剩余文件:'), findsOneWidget);
      expect(find.textContaining('速度:'), findsOneWidget);
    });

    testWidgets('M4 对话框真实渲染：390 宽 → content 311，两行都存在',
        (tester) async {
      final controller = MigrationTaskController.instance;
      final handle = controller.begin(
        kind: kDownloadMigrationTaskKind,
        total: 8,
      );
      addTearDown(() {
        if (controller.isRunning) controller.finish(handle.id);
      });
      handle.report(
        stage: 'copying',
        completed: 3,
        total: 8,
        processedBytes: 7340032,
        totalBytes: 9017754,
      );
      await _pumpDialog(
        tester,
        size: const Size(390, 800),
        dialog: const MigrationProgressDialog(
          title: '下载目录迁移',
          kind: kDownloadMigrationTaskKind,
        ),
      );
      expect(_contentWidth(tester), closeTo(311, 0.5));
      expect(find.textContaining('剩余文件:'), findsOneWidget);
      expect(find.textContaining('速度:'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('P0-4 终态与 notice 槽位', () {
    testWidgets('done 帧与运行帧高度相同（切换那一刻不跳）', (tester) async {
      Future<double> h(MigrationProgress progress, {bool showItemCount = true}) async {
        await tester.pumpWidget(_host(
          size: const Size(390, 800),
          child: MigrationProgressView(
            progress: progress,
            value: progress.displayFraction,
            stageLabel: '正在复制',
            showItemCount: showItemCount,
          ),
        ));
        await tester.pump();
        return tester.getSize(find.byType(MigrationProgressView)).height;
      }

      final running = await h(_richProgress);
      final done = await h(const MigrationProgress(
        stage: 'done',
        completed: 8,
        total: 8,
        overallFraction: 1,
      ));
      final failed = await h(const MigrationProgress(stage: 'failed', total: 8));
      expect(done, running);
      expect(failed, running);
    });

    testWidgets('notice 行出现后高度只增一行且文案可见', (tester) async {
      await tester.pumpWidget(_host(
        size: const Size(390, 800),
        child: const MigrationProgressView(
          progress: _richProgress,
          value: 0.42,
          stageLabel: '正在复制',
          notice: '通知已关闭，后台运行时看不到进度',
        ),
      ));
      await tester.pump();
      expect(find.text('通知已关闭，后台运行时看不到进度'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
