/// 077 P1 / 079 P0-1..P0-4：统一进度视图 / 可重新打开的进度对话框。
///
/// 079 只改了两条 `（x / y）` 断言（全角括号的条目字节行已删掉，改为
/// `showEntryBytes` 开关 + 文件名行尾固定 96dp 段），其余断言逐字保持。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/migration_progress_dialog.dart';
import 'package:picakeep/components/migration_progress_view.dart';
import 'package:picakeep/components/progress_bar.dart';
import 'package:picakeep/foundation/migration_task.dart';

Widget _host(Widget child) => MaterialApp(
      home: MediaQuery(
        data: const MediaQueryData(
          size: Size(420, 800),
          disableAnimations: true,
        ),
        child: Scaffold(body: Center(child: child)),
      ),
    );

void main() {
  tearDown(() {
    final controller = MigrationTaskController.instance;
    final current = controller.current;
    if (current != null) controller.finish(current.id);
  });

  testWidgets('Pixiv 文件数按扫描/复制增长，按清理减少', (tester) async {
    Future<void> pump(MigrationProgress progress) async {
      await tester.pumpWidget(_host(MigrationProgressView(
        progress: progress,
        value: progress.displayFraction,
        stageLabel: '正在迁移 Pixiv 下载',
        showItemCount: false,
        showFileProgressCount: true,
      )));
      await tester.pumpAndSettle();
    }

    await pump(const MigrationProgress(
      stage: 'preparing',
      completed: 12,
      unit: MigrationUnit.files,
      overallFraction: 0.02,
    ));
    expect(find.text('已扫描 12 个文件'), findsOneWidget);

    await pump(const MigrationProgress(
      stage: 'copy',
      completed: 7,
      total: 12,
      unit: MigrationUnit.files,
      processedBytes: 70,
      totalBytes: 120,
      overallFraction: 0.5,
    ));
    expect(find.text('已复制 7 / 12 个文件'), findsOneWidget);

    await pump(const MigrationProgress(
      stage: 'cleaning',
      completed: 7,
      total: 12,
      unit: MigrationUnit.files,
      processedBytes: 120,
      totalBytes: 120,
      overallFraction: 0.94,
    ));
    expect(find.text('剩余文件: 5'), findsOneWidget);
  });

  testWidgets('视图显示阶段/百分比/字节/速度/ETA/当前文件', (tester) async {
    const progress = MigrationProgress(
      stage: 'copy',
      completed: 1,
      total: 3,
      currentEntry: '作品A',
      unit: MigrationUnit.bytes,
      processedBytes: 500,
      totalBytes: 1000,
      bytesPerSecond: 500,
      eta: Duration(seconds: 1),
      currentEntryBytes: 100,
      currentEntryTotalBytes: 200,
      overallFraction: 0.5,
    );
    await tester.pumpWidget(_host(const MigrationProgressView(
      progress: progress,
      value: 0.5,
      stageLabel: '正在复制',
    )));
    await tester.pump();

    expect(find.text('正在复制'), findsOneWidget);
    expect(find.text('50%'), findsOneWidget);
    // 122：不再显示条目计数（1 / 3），只显示大小。
    expect(find.text('1 / 3'), findsNothing);
    expect(find.text('500 B / 1000 B'), findsOneWidget);
    expect(find.textContaining('500 B/s'), findsOneWidget);
    // 130：不再显示剩余时间
    expect(find.textContaining('剩余约'), findsNothing);
    expect(find.text('作品A'), findsNothing); // 125：不再显示条目名
    // 079 P0-3：条目字节默认不显示，也不再带全角括号。
    expect(find.text('（100 B / 200 B）'), findsNothing);
    expect(tester.widget<PkProgressBar>(find.byType(PkProgressBar)).value, 0.5);
  });

  testWidgets('totalBytes<=0：value 为 null、显示“计算中/正在统计大小”', (tester) async {
    const progress = MigrationProgress(
      stage: 'copy',
      completed: 0,
      total: 0,
      unit: MigrationUnit.bytes,
    );
    await tester.pumpWidget(_host(const MigrationProgressView(
      progress: progress,
      value: null,
      stageLabel: '正在复制',
    )));
    await tester.pump();
    expect(
        tester.widget<PkProgressBar>(find.byType(PkProgressBar)).value, isNull);
    expect(find.text('计算中'), findsOneWidget);
    expect(find.text('正在统计大小…'), findsOneWidget);
    expect(find.textContaining('0%'), findsNothing);
  });

  testWidgets('showByteTotals:false 不出现任务级字节行', (tester) async {
    const progress = MigrationProgress(
      stage: 'batch',
      completed: 1,
      total: 2,
      currentEntry: '作品A',
      currentEntryBytes: 10,
      currentEntryTotalBytes: 20,
    );
    await tester.pumpWidget(_host(const MigrationProgressView(
      progress: progress,
      value: 0.5,
      stageLabel: '正在处理文件操作',
      showByteTotals: false,
    )));
    await tester.pump();
    expect(find.textContaining('已处理'), findsNothing);
    expect(find.text('正在统计大小…'), findsNothing);
    expect(find.text('作品A'), findsNothing); // 125：不再显示条目名
    // 079 P0-3：条目字节默认关掉（原断言是 `（10 B / 20 B）`）。
    expect(find.text('（10 B / 20 B）'), findsNothing);
  });

  testWidgets('对话框只观察当前任务；关闭不取消', (tester) async {
    final controller = MigrationTaskController.instance;
    final handle = controller.begin(
      kind: 'test_a',
      total: 3,
      unit: MigrationUnit.items,
    );
    handle.report(stage: 'moving', completed: 1, total: 3, currentEntry: '作品A');

    await tester.pumpWidget(_host(const MigrationProgressDialog(
      title: '测试迁移',
      kind: 'test_a',
    )));
    await tester.pump();
    expect(find.text('正在处理文件'), findsOneWidget);
    expect(find.text('作品A'), findsNothing); // 125：不再显示条目名
    expect(controller.isRunning, isTrue);

    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(MigrationProgressDialog), findsNothing);
    expect(controller.isRunning, isTrue, reason: '关闭对话框不取消任务');
  });

  group('133 M4（下载目录迁移）两行：剩余文件 + 速度', () {
    testWidgets('扫描显示实际文件数，前置检查显示准备阶段', (tester) async {
      const scanning = MigrationProgress(
        stage: 'scanning',
        completed: 25,
        total: 0,
        unit: MigrationUnit.files,
      );
      await tester.pumpWidget(_host(const MigrationProgressView(
        progress: scanning,
        value: null,
        stageLabel: '正在统计大小',
        showRemainingTotals: true,
      )));
      await tester.pump();

      expect(find.textContaining('已扫描 25 个文件'), findsOneWidget);
      expect(find.textContaining('108'), findsNothing);

      const preparing = MigrationProgress(
        stage: 'preparing',
        completed: 25,
        total: 0,
        unit: MigrationUnit.files,
      );
      await tester.pumpWidget(_host(const MigrationProgressView(
        progress: preparing,
        value: null,
        stageLabel: '正在准备复制',
        showRemainingTotals: true,
      )));
      await tester.pump();

      expect(find.text('正在准备复制'), findsOneWidget);
      expect(find.text('准备中'), findsOneWidget);
      expect(find.textContaining('已扫描 25 个文件'), findsOneWidget);
      expect(find.text('速度: —'), findsOneWidget);

      const copying = MigrationProgress(
        stage: 'copying',
        completed: 0,
        total: 80,
        unit: MigrationUnit.files,
        totalBytes: 800,
      );
      await tester.pumpWidget(_host(const MigrationProgressView(
        progress: copying,
        value: 0,
        stageLabel: '正在复制',
        showRemainingTotals: true,
      )));
      await tester.pump();
      expect(find.textContaining('已扫描'), findsNothing);
      expect(find.textContaining('剩余文件: 80'), findsOneWidget);
    });

    testWidgets('视图渲染「剩余文件: N (剩余/总)」与「速度: x.xxM/s」两行', (tester) async {
      const progress = MigrationProgress(
        stage: 'copying',
        completed: 2,
        total: 10,
        unit: MigrationUnit.items,
        processedBytes: 100,
        totalBytes: 1000,
        currentEntryBytes: 50,
        bytesPerSecond: 12.58 * 1024 * 1024,
        overallFraction: 0.2,
      );
      await tester.pumpWidget(_host(const MigrationProgressView(
        progress: progress,
        value: 0.2,
        stageLabel: '正在复制',
        showByteTotals: false,
        showRemainingTotals: true,
      )));
      await tester.pump();

      // 括号里必须是「剩余 / 总」：1000 − (100 + 50) = 850。
      expect(find.text('剩余文件: 8 (850 B/1000 B)'), findsOneWidget);
      expect(find.text('速度: 12.58M/s'), findsOneWidget);
      // 不是「已处理 / 总量」的旧字节行。
      expect(find.text('100 B / 1000 B'), findsNothing);
      expect(find.textContaining('计算中'), findsNothing);
    });

    testWidgets('M4 对话框按 kind 打开两行（非 M4 kind 仍是旧字节行）', (tester) async {
      final controller = MigrationTaskController.instance;
      final handle = controller.begin(
        kind: kDownloadMigrationTaskKind,
        total: 10,
      );
      handle.report(
        stage: 'copying',
        completed: 2,
        total: 10,
        processedBytes: 100,
        totalBytes: 1000,
      );

      await tester.pumpWidget(_host(
        const MigrationProgressDialog(
            title: '下载目录迁移', kind: kDownloadMigrationTaskKind),
      ));
      await tester.pump();
      expect(find.textContaining('剩余文件: 8'), findsOneWidget);
      expect(find.textContaining('速度:'), findsOneWidget);
      expect(find.textContaining('计算中'), findsNothing);
      expect(find.text('100 B / 1000 B'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      handle.finish();
      // 非 M4 kind：同样的字节数据必须仍渲染旧的「已处理 / 总量」字节行。
      final other = controller.begin(kind: 'test_other', total: 10);
      other.report(
        stage: 'copying',
        completed: 2,
        total: 10,
        processedBytes: 100,
        totalBytes: 1000,
      );
      await tester.pumpWidget(_host(
        const MigrationProgressDialog(title: '其它迁移', kind: 'test_other'),
      ));
      await tester.pump();
      expect(find.text('100 B / 1000 B'), findsOneWidget);
      expect(find.textContaining('剩余文件'), findsNothing);
      other.finish();
    });

    testWidgets('M4 未知总量写「统计中」，绝不写 0 / 0 B 或「计算中」', (tester) async {
      const progress = MigrationProgress(
        stage: 'copying',
        completed: 0,
        total: 4,
      );
      await tester.pumpWidget(_host(const MigrationProgressView(
        progress: progress,
        value: null,
        stageLabel: '正在统计大小',
        showByteTotals: false,
        showRemainingTotals: true,
      )));
      await tester.pump();
      expect(find.text('剩余文件: 4 (统计中)'), findsOneWidget);
      expect(find.text('速度: 统计中'), findsOneWidget);
      expect(find.text('统计中'), findsOneWidget); // 百分比槽位
      expect(find.textContaining('计算中'), findsNothing);
      expect(find.textContaining('0 B'), findsNothing);
    });

    testWidgets('M4 首帧无进度：两行都写「统计中」，行数不减', (tester) async {
      await tester.pumpWidget(_host(const MigrationProgressView(
        progress: null,
        value: null,
        stageLabel: '正在准备...',
        showByteTotals: false,
        showRemainingTotals: true,
      )));
      await tester.pump();
      expect(find.text('已扫描 0 个文件'), findsOneWidget);
      expect(find.text('速度: 统计中'), findsOneWidget);
      expect(find.textContaining('计算中'), findsNothing);
    });

    testWidgets('M4 运行态但还没算出速度：写「—」，不写「速度计算中」', (tester) async {
      const progress = MigrationProgress(
        stage: 'copying',
        completed: 1,
        total: 4,
        processedBytes: 10,
        totalBytes: 100,
      );
      await tester.pumpWidget(_host(const MigrationProgressView(
        progress: progress,
        value: 0.1,
        stageLabel: '正在复制',
        showByteTotals: false,
        showRemainingTotals: true,
      )));
      await tester.pump();
      expect(find.text('速度: —'), findsOneWidget);
      expect(find.textContaining('计算中'), findsNothing);
      expect(find.textContaining('剩余时间'), findsNothing);
    });

    testWidgets('showByteTotals 与 showRemainingTotals 同时为真：只出两行，不叠第三行',
        (tester) async {
      const progress = MigrationProgress(
        stage: 'copying',
        completed: 2,
        total: 10,
        processedBytes: 100,
        totalBytes: 1000,
        bytesPerSecond: 2048,
        overallFraction: 0.2,
      );
      await tester.pumpWidget(_host(const MigrationProgressView(
        progress: progress,
        value: 0.2,
        stageLabel: '正在复制',
        showByteTotals:
            true, // app_settings 的 `_MigrationProgressDialog` 就是这样传的
        showRemainingTotals: true,
      )));
      await tester.pump();
      expect(find.textContaining('剩余文件: 8'), findsOneWidget);
      expect(find.text('速度: 2.00K/s'), findsOneWidget);
      expect(find.text('100 B / 1000 B'), findsNothing);
      expect(find.text('正在统计大小…'), findsNothing);
    });

    testWidgets('M4 速度格式：<1K 按整数 B/s，≥1K 固定两位小数 + K/M/G 后缀', (tester) async {
      Future<String> speedLine(double bps) async {
        final progress = MigrationProgress(
          stage: 'copying',
          completed: 1,
          total: 4,
          processedBytes: 10,
          totalBytes: 100,
          bytesPerSecond: bps,
          overallFraction: 0.1,
        );
        await tester.pumpWidget(_host(MigrationProgressView(
          progress: progress,
          value: 0.1,
          stageLabel: '正在复制',
          showByteTotals: false,
          showRemainingTotals: true,
        )));
        await tester.pump();
        final text =
            tester.widgetList<Text>(find.textContaining('速度: ')).single.data!;
        return text;
      }

      expect(await speedLine(512), '速度: 512B/s');
      expect(await speedLine(1536), '速度: 1.50K/s');
      expect(await speedLine(12.58 * 1024 * 1024), '速度: 12.58M/s');
      expect(await speedLine(double.nan), '速度: —');
    });

    testWidgets('M4 1.4GB 场景：83% / 238 MB 与剩余 83 项自洽', (tester) async {
      const total = 1400 * 1024 * 1024;
      const processed = 1162 * 1024 * 1024;
      const progress = MigrationProgress(
        stage: 'copying',
        completed: 17,
        total: 100,
        processedBytes: processed,
        totalBytes: total,
        bytesPerSecond: 12.34 * 1024 * 1024,
        overallFraction: 0.83,
      );
      await tester.pumpWidget(_host(const MigrationProgressView(
        progress: progress,
        value: 0.83,
        stageLabel: '正在复制',
        showByteTotals: false,
        showRemainingTotals: true,
      )));
      await tester.pump();

      expect(find.text('83%'), findsOneWidget);
      expect(find.text('剩余文件: 83 (238 MB/1.4 GB)'), findsOneWidget);
      expect(
        progress.remainingBytes / total,
        closeTo(1 - progress.displayFraction!, 0.01),
      );
    });

    testWidgets('M4 终态：剩余文件与速度都写「—」', (tester) async {
      const done = MigrationProgress(
        stage: 'done',
        completed: 4,
        total: 4,
        overallFraction: 1,
      );
      await tester.pumpWidget(_host(const MigrationProgressView(
        progress: done,
        value: 1,
        stageLabel: '已完成',
        showByteTotals: false,
        showRemainingTotals: true,
      )));
      await tester.pump();
      expect(find.text('剩余文件: —'), findsOneWidget);
      expect(find.text('速度: —'), findsOneWidget);
      expect(find.textContaining('计算中'), findsNothing);
    });

    testWidgets('M4 清理阶段冻结上一次速度，不出现「正在收尾」', (tester) async {
      const cleaning = MigrationProgress(
        stage: 'cleaningUp',
        completed: 83,
        total: 100,
        processedBytes: 1200,
        totalBytes: 1400,
        // bytesPerSecond 已被壳清空，只剩冻结值；视图必须继续显示数字。
        lastKnownBytesPerSecond: 12.34 * 1024 * 1024,
        overallFraction: 0.83,
      );
      await tester.pumpWidget(_host(const MigrationProgressView(
        progress: cleaning,
        value: 0.83,
        stageLabel: '正在清理旧目录',
        showByteTotals: false,
        showRemainingTotals: true,
      )));
      await tester.pump();
      expect(find.text('速度: 12.34M/s'), findsOneWidget);
      expect(find.textContaining('正在收尾'), findsNothing);
      expect(find.textContaining('计算中'), findsNothing);
      expect(find.textContaining('剩余时间'), findsNothing);
    });

    testWidgets('M4 清理阶段从未有过速度：写「—」，不写 0B/s/文案', (tester) async {
      const cleaning = MigrationProgress(
        stage: 'cleaningUp',
        completed: 4,
        total: 4,
        processedBytes: 100,
        totalBytes: 100,
        overallFraction: 0.95,
      );
      await tester.pumpWidget(_host(const MigrationProgressView(
        progress: cleaning,
        value: 0.95,
        stageLabel: '正在清理旧目录',
        showByteTotals: false,
        showRemainingTotals: true,
      )));
      await tester.pump();
      expect(find.text('速度: —'), findsOneWidget);
      expect(find.textContaining('0B/s'), findsNothing);
      expect(find.textContaining('正在收尾'), findsNothing);
    });
  });

  group('079 P0-4：完成/失败/收尾态不再显示“计算中”', () {
    Widget view(MigrationProgress progress, {bool showItemCount = true}) =>
        _host(MigrationProgressView(
          progress: progress,
          value: progress.displayFraction,
          stageLabel: '正在迁移',
          showItemCount: showItemCount,
        ));

    testWidgets('done + showItemCount:true → 已完成 · 共 N 项，无“计算中”',
        (tester) async {
      const progress = MigrationProgress(
        stage: 'done',
        completed: 3,
        total: 3,
        overallFraction: 1,
      );
      await tester.pumpWidget(view(progress));
      await tester.pump();
      expect(find.text('100%'), findsOneWidget);
      expect(find.text('已完成 · 共 3 项'), findsOneWidget);
      expect(find.textContaining('计算中'), findsNothing);
    });

    testWidgets('done + unit:files（M4）→ 已完成 · 共 N 个文件', (tester) async {
      const progress = MigrationProgress(
        stage: 'done',
        completed: 4,
        total: 4,
        // M4 的 total 是文件数：文案必须写「个文件」，不能写「项」。
        unit: MigrationUnit.files,
        overallFraction: 1,
      );
      await tester.pumpWidget(view(progress));
      await tester.pump();
      expect(find.text('已完成 · 共 4 个文件'), findsOneWidget);
      expect(find.textContaining('共 4 项'), findsNothing);
    });

    testWidgets('done + showItemCount:false（M2 形态，total 是阶段数）→ 只说“已完成”',
        (tester) async {
      const progress = MigrationProgress(
        stage: 'done',
        completed: 6,
        total: 6,
        unit: MigrationUnit.stages,
        overallFraction: 1,
      );
      await tester.pumpWidget(view(progress, showItemCount: false));
      await tester.pump();
      expect(find.text('已完成'), findsOneWidget);
      expect(find.textContaining('共 6 项'), findsNothing);
      expect(find.textContaining('计算中'), findsNothing);
    });

    testWidgets('done + total:0 → 已完成（不写“共 0 项”）', (tester) async {
      const progress = MigrationProgress(stage: 'done');
      await tester.pumpWidget(view(progress));
      await tester.pump();
      expect(find.text('已完成'), findsOneWidget);
      expect(find.textContaining('共 0 项'), findsNothing);
    });

    testWidgets('failed → 已失败，无“计算中”', (tester) async {
      const progress = MigrationProgress(stage: 'failed', total: 4);
      await tester.pumpWidget(view(progress));
      await tester.pump();
      expect(find.text('已失败'), findsOneWidget);
      expect(find.textContaining('计算中'), findsNothing);
    });

    testWidgets('cleaningUp + 字节已搬完 → 正在收尾，无“计算中”', (tester) async {
      const progress = MigrationProgress(
        stage: 'cleaningUp',
        completed: 2,
        total: 4,
        processedBytes: 100,
        totalBytes: 100,
        overallFraction: 0.95,
      );
      await tester.pumpWidget(view(progress));
      await tester.pump();
      expect(find.text('正在收尾'), findsOneWidget);
      expect(find.textContaining('计算中'), findsNothing);
    });

    // 079 复查 should 5：清理阶段有 failed 条目时 `processedBytes < totalBytes`
    // 恒成立（R-P0-7d 承认这是允许的）。旧判据会在"正在清理旧目录"下面写
    // "速度计算中" —— 而清理阶段一个字节都不流动，那是假话。
    testWidgets('cleaningUp + 有失败条目（processed < total）→ 仍是“正在收尾”',
        (tester) async {
      const progress = MigrationProgress(
        stage: 'cleaningUp',
        completed: 3,
        total: 4,
        processedBytes: 60,
        totalBytes: 100,
        overallFraction: 0.93,
      );
      await tester.pumpWidget(view(progress));
      await tester.pump();
      expect(find.text('正在收尾'), findsOneWidget);
      expect(find.textContaining('计算中'), findsNothing);
    });

    testWidgets('M2 的 published/cleaning/rebased 也走“正在收尾”', (tester) async {
      for (final stage in <String>['published', 'cleaning', 'rebased']) {
        const total = 100;
        final progress = MigrationProgress(
          stage: stage,
          completed: 2,
          total: 6,
          unit: MigrationUnit.stages,
          processedBytes: 60,
          totalBytes: total,
          overallFraction: 0.9,
        );
        await tester.pumpWidget(view(progress, showItemCount: false));
        await tester.pump();
        expect(find.text('正在收尾'), findsOneWidget, reason: '阶段 $stage');
        expect(find.textContaining('计算中'), findsNothing, reason: '阶段 $stage');
      }
    });

    testWidgets('收尾阶段但总量未知（totalBytes==0）→ 仍诚实写“计算中”', (tester) async {
      const progress = MigrationProgress(
        stage: 'cleaningUp',
        completed: 2,
        total: 4,
        overallFraction: 0.95,
      );
      await tester.pumpWidget(view(progress));
      await tester.pump();
      expect(find.text('速度计算中'), findsOneWidget);
    });

    testWidgets('运行态且字节没搬完 → 仍诚实写“计算中”', (tester) async {
      const progress = MigrationProgress(
        stage: 'copying',
        completed: 1,
        total: 4,
        processedBytes: 10,
        totalBytes: 100,
        overallFraction: 0.2,
      );
      await tester.pumpWidget(view(progress));
      await tester.pump();
      expect(find.text('速度计算中'), findsOneWidget);
    });

    testWidgets('统计阶段速度槽位写“统计中”，不写计算中/0 B/s', (tester) async {
      // 壳在统计阶段把 rates 显式置 null（不是 0 B/s）。
      const progress = MigrationProgress(stage: 'scanning', total: 4);
      await tester.pumpWidget(view(progress));
      await tester.pump();
      expect(find.text('统计中'), findsOneWidget);
      expect(find.textContaining('计算中'), findsNothing);
      expect(find.textContaining('0 B/s'), findsNothing);
    });

    testWidgets('字节计数都为 0 的运行帧同样走“统计中”', (tester) async {
      const progress = MigrationProgress(stage: 'start');
      await tester.pumpWidget(view(progress));
      await tester.pump();
      expect(find.text('统计中'), findsOneWidget);
    });
  });
}
