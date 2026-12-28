/// M2（Pixiv 下载根整库搬迁）的阶段进度与续跑入口（066 §4.3 / §4.5）。
///
/// 分两组：
/// 1. **纯函数组**：阶段 → 显示值 / 文案的映射，不碰文件系统；
/// 2. **契约组**：`pendingPixivRootMove` 只读访问器、公开
///    `PixivRootMoveDialog` 的 `showDialog<bool>` 返回值契约。
///
/// 关键在于证明「迁移失败时设置不会被切」与「resume 且 from/to 为 null 时
/// 标题降级而不抛空指针」——这两条都不会自己报错，只会让用户看到错的状态。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/components/progress_bar.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_locations.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:sqlite3/open.dart';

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

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace = await Directory.systemTemp.createTemp('pk66_root_progress_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
  });
  tearDownAll(() async {
    PathProviderPlatform.instance = provider;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上可能还有句柄；留在临时目录里即可。
    }
  });
  setUp(() async {
    final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
    if (journal.existsSync()) await journal.delete();
  });

  group('纯函数组：阶段映射', () {
    test('6 个阶段返回约定值，未知阶段回落 0.02', () {
      expect(pixivRootMoveStageProgress('preparing'), 0.02);
      expect(pixivRootMoveStageProgress('copy'), 0.10);
      expect(pixivRootMoveStageProgress('published'), 0.86);
      expect(pixivRootMoveStageProgress('cleaning'), 0.92);
      expect(pixivRootMoveStageProgress('cleaned'), 0.96);
      expect(pixivRootMoveStageProgress('rebased'), 0.99);
      expect(pixivRootMoveStageProgress('unknown'), 0.02);
      expect(pixivRootMoveStageProgress(''), 0.02);
    });

    test('阶段值单调不减（copy 段是大头，之后每档只小步推进）', () {
      const order = [
        'preparing',
        'copy',
        'published',
        'cleaning',
        'cleaned',
        'rebased',
      ];
      var previous = -1.0;
      for (final stage in order) {
        final value = pixivRootMoveStageProgress(stage);
        expect(value, greaterThan(previous), reason: '$stage 必须比上一档大');
        expect(value, lessThan(1), reason: '$stage 不能冒充"已完成"');
        previous = value;
      }
    });

    test('copy 段文案是“正在复制”（字节级进度已存在），未知阶段有兜底文案', () {
      expect(pixivRootMoveStageLabel('copy'), '正在复制');
      expect(pixivRootMoveStageLabel('preparing'), '正在计算文件清单');
      // 078 §P0-4：根切换后移到 `cleaned`，`published` 只做校验，文案必须
      // 与后端顺序一致（否则就是把"假完成"从代码搬到 UI）。
      expect(pixivRootMoveStageLabel('published'), '正在校验新根');
      expect(pixivRootMoveStageLabel('cleaning'), '正在清理旧目录');
      expect(pixivRootMoveStageLabel('cleaned'), '正在切换下载根');
      expect(pixivRootMoveStageLabel('rebased'), '正在收尾');
      expect(pixivRootMoveStageLabel('unknown'), '正在迁移');
      // 任何阶段的文案都不许出现"百分比"式的假进度暗示。
      for (final stage in [
        'preparing',
        'copy',
        'published',
        'cleaning',
        'cleaned',
        'rebased',
        'unknown',
      ]) {
        expect(pixivRootMoveStageLabel(stage), isNot(contains('%')));
      }
    });
  });

  group('契约组：pendingPixivRootMove 只读访问器', () {
    test('无 journal 时返回 null', () {
      expect(hasPendingPixivRootMove, isFalse);
      expect(pendingPixivRootMove, isNull);
    });

    test('有 journal 时返回 from/to/stage，且不修改文件', () {
      final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
      journal.parent.createSync(recursive: true);
      final payload = jsonEncode(<String, dynamic>{
        'from': p.join(workspace.path, 'a'),
        'to': p.join(workspace.path, 'b'),
        'temporary': p.join(workspace.path, 'b.pixiv_pending_x'),
        'stage': 'copy',
        'libraryId': 'lib-1',
      });
      journal.writeAsStringSync(payload);
      final before = journal.readAsStringSync();

      expect(hasPendingPixivRootMove, isTrue);
      final pending = pendingPixivRootMove;
      expect(pending, isNotNull);
      expect(pending!.from, p.join(workspace.path, 'a'));
      expect(pending.to, p.join(workspace.path, 'b'));
      expect(pending.stage, 'copy');
      expect(journal.readAsStringSync(), before, reason: '只读，不得改文件');
    });

    test('journal 是坏 JSON：hasPending 仍为真，但 pending 返回 null（判据分叉）',
        () {
      final journal = File(p.join(App.dataPath, 'pixiv_root_move.json'));
      journal.parent.createSync(recursive: true);
      journal.writeAsStringSync('{ 这不是 json');

      expect(hasPendingPixivRootMove, isTrue,
          reason: '显示"有未完成迁移"必须用存在性判据，宁可提示也不要漏');
      expect(pendingPixivRootMove, isNull,
          reason: '读不出来就当没有，调用方必须按可空处理（不得 pending!.to）');
    });
  });

  group('契约组：PixivRootMoveDialog 的 showDialog<bool> 返回', () {
    /// 用注入 runner 挂对话框，返回 `showDialog<bool>` 的结果。
    Future<bool?> Function() openDialog(
      WidgetTester tester, {
      String? from,
      String? to,
      bool resume = false,
      required bool Function() shouldFail,
      List<String>? stages,
    }) {
      return () async {
        bool? result;
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  result = await showDialog<bool>(
                    context: context,
                    barrierDismissible: false,
                    builder: (_) => PixivRootMoveDialog(
                      from: from,
                      to: to,
                      resume: resume,
                      runner: ({                        String? from,
                        String? to,
                        bool resume = false,
                        void Function(String stage)? afterStage,
                      }) async {
                        for (final stage in stages ?? const <String>[]) {
                          afterStage?.call(stage);
                        }
                        if (shouldFail()) {
                          throw StateError('迁移目标内容冲突');
                        }
                        afterStage?.call('rebased');
                      },
                    ),
                  );
                },
                child: const Text('开始'),
              ),
            ),
          ),
        ));
        await tester.tap(find.text('开始'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        return result;
      };
    }

    testWidgets('成功 → pop(true)，进度条走满、能按返回键关闭', (tester) async {
      final open = openDialog(
        tester,
        from: p.join(workspace.path, 'a'),
        to: p.join(workspace.path, 'b'),
        resume: false,
        shouldFail: () => false,
        stages: const ['preparing', 'copy', 'published'],
      );
      await open();
      expect(find.widgetWithText(TextButton, '完成'), findsOneWidget);
      final bar = tester.widget<PkProgressBar>(find.byType(PkProgressBar));
      expect(bar.value, 1, reason: '成功必须显示 100%，不能停在 99%');
      await tester.tap(find.widgetWithText(TextButton, '完成'));
      await tester.pumpAndSettle();
      expect(find.byType(PixivRootMoveDialog), findsNothing);
    });

    testWidgets('失败 → 文案留在框内、只有点「关闭」才 pop(false)', (tester) async {
      // 这里用 `runAsync` 之外的普通 pump：runner 是同步抛出的。
      bool? captured;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                captured = await showDialog<bool>(
                  context: context,
                  barrierDismissible: false,
                  builder: (_) => PixivRootMoveDialog(
                    from: p.join(workspace.path, 'a'),
                    to: p.join(workspace.path, 'b'),
                    resume: false,
                    runner: ({                      String? from,
                        String? to,
                        bool resume = false,
                      void Function(String stage)? afterStage,
                    }) async {
                      afterStage?.call('copy');
                      throw StateError('迁移目标内容冲突');
                    },
                  ),
                );
              },
              child: const Text('开始'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('开始'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 失败态：对话框**还在**，异常文案在框内，且没静默关闭。
      expect(find.byType(PixivRootMoveDialog), findsOneWidget,
          reason: '失败不得直接关窗（否则调用方拿不到"失败"这件事）');
      expect(find.textContaining('迁移目标内容冲突'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('关闭'), findsOneWidget);
      expect(captured, isNull, reason: '用户还没点「关闭」，不能已返回');

      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(captured, isFalse, reason: '「关闭」必须返回 false');
    });

    testWidgets('resume 且 from/to 均为 null：标题降级、不抛空指针', (tester) async {
      final open = openDialog(
        tester,
        from: null,
        to: null,
        resume: true,
        shouldFail: () => false,
        stages: const ['published', 'cleaning'],
      );
      await open();
      expect(find.text('继续未完成的下载根迁移'), findsOneWidget,
          reason: '拿不到 journal 内容时必须降级标题，不能用 from! / to! 硬取');
      expect(tester.takeException(), isNull);
      await tester.tap(find.widgetWithText(TextButton, '完成'));
      await tester.pumpAndSettle();
    });

    testWidgets('运行中按返回键关不掉，完成态可以关', (tester) async {
      final gate = Completer<void>();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog<bool>(
                context: context,
                barrierDismissible: false,
                builder: (_) => PixivRootMoveDialog(
                  from: p.join(workspace.path, 'a'),
                  to: p.join(workspace.path, 'b'),
                  resume: false,
                  runner: ({                    String? from,
                        String? to,
                        bool resume = false,
                    void Function(String stage)? afterStage,
                  }) async {
                    afterStage?.call('copy');
                    await gate.future;
                  },
                ),
              ),
              child: const Text('开始'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('开始'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(PixivRootMoveDialog), findsOneWidget);
      expect(find.text('正在复制'), findsOneWidget,
          reason: 'copy 段已升级为字节级，不再写“不细分进度”');

      // 运行中按系统返回键：PopScope 挡住，对话框仍在。
      final popped = await tester.binding.handlePopRoute();
      await tester.pump();
      expect(popped, isTrue);
      expect(find.byType(PixivRootMoveDialog), findsOneWidget,
          reason: '迁移没有取消语义，运行中关掉会让用户以为中断了');

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextButton, '完成'), findsOneWidget);
    });
  });

  group('077 P1：M2 copy 段字节插值', () {
    test('copy 段 0.10→0.86 单调，published 后不回退', () async {
      final from = p.join(workspace.path, 'm2_copy_from');
      final to = p.join(workspace.path, 'm2_copy_to');
      final source = PixivLibrary(from);
      await source.initialize();
      await File(p.join(source.root, 'data.bin')).writeAsString('0123456789');

      final controller = MigrationTaskController.instance;
      final fractions = <double>[];
      final units = <MigrationUnit>{};
      final nonCopyProcessed = <int>[];
      var sawBytesStage = false;
      void listener() {
        final progress = controller.progress;
        if (progress == null) return;
        if (progress.stage == 'copy') {
          sawBytesStage = sawBytesStage || progress.unit == MigrationUnit.bytes;
          final fraction = progress.displayFraction;
          if (fraction != null) fractions.add(fraction);
        } else if (progress.stage == 'published') {
          final fraction = progress.displayFraction;
          if (fraction != null) fractions.add(fraction);
        }
        if (progress.stage == 'published' || progress.stage == 'cleaning') {
          nonCopyProcessed.add(progress.processedBytes);
        }
        units.add(progress.unit);
      }

      controller.addListener(listener);
      addTearDown(() => controller.removeListener(listener));
      await relocatePixivLibrary(from, to);

      expect(sawBytesStage, isTrue, reason: 'copy 段必须用 bytes 单位');
      expect(units, contains(MigrationUnit.stages));
      expect(nonCopyProcessed, isNotEmpty);
      expect(nonCopyProcessed.every((value) => value > 0), isTrue,
          reason: 'published/cleaning 必须保留最后一次 copy 字节，不能归零');
      expect(fractions, isNotEmpty);
      for (var i = 1; i < fractions.length; i++) {
        expect(fractions[i], greaterThanOrEqualTo(fractions[i - 1]),
            reason: 'copy 段与 published 不能回退');
      }
      expect(fractions.first, greaterThanOrEqualTo(0.10));
      expect(fractions.last, greaterThanOrEqualTo(0.86));
      expect(controller.isRunning, isFalse);
      expect(controller.progress!.displayFraction, 1.0,
          reason: 'finish 后必须 100%，不能停在 rebased 的 0.99');
    });
  });

  testWidgets('077：注入 task 失败后重试，runner 调用 +1（不复用旧 task）',
      (tester) async {
    var runnerCalls = 0;
    bool? captured;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              captured = await showDialog<bool>(
                context: context,
                barrierDismissible: false,
                builder: (_) => PixivRootMoveDialog(
                  from: p.join(workspace.path, 'a'),
                  to: p.join(workspace.path, 'b'),
                  task: Future<void>.error(StateError('首轮失败')),
                  runner: ({
                    String? from,
                    String? to,
                    bool resume = false,
                    void Function(String stage)? afterStage,
                  }) async {
                    runnerCalls++;
                    afterStage?.call('rebased');
                  },
                ),
              );
            },
            child: const Text('开始'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('开始'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('重试'), findsOneWidget);
    // 080 复查 must-fix 5：失败帧的 stage 必须是 `failed`（本地兜底不能再传 `_stage`），
    // 否则 `_byteTotalsText` 的 failed 分支不可达，用户会看到"已失败"下面还写着
    // "正在统计大小…"。
    expect(find.text('已失败'), findsOneWidget);
    expect(find.text('正在统计大小…'), findsNothing);
    expect(find.textContaining('速度计算中'), findsNothing);
    // 080 复查 should 2：顶部阶段文案不能还写"正在迁移"。
    expect(find.text('迁移失败'), findsOneWidget);
    expect(find.text('正在迁移'), findsNothing);

    await tester.tap(find.text('重试'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(runnerCalls, 1, reason: '重试必须新建 future，不能再次 await 旧 task');
    expect(find.widgetWithText(TextButton, '完成'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '完成'));
    await tester.pumpAndSettle();
    expect(captured, isTrue);
  });

  testWidgets('077：注入 task 成功 → _done、100%、解除 PopScope', (tester) async {
    bool? captured;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              captured = await showDialog<bool>(
                context: context,
                barrierDismissible: false,
                builder: (_) => PixivRootMoveDialog(
                  from: p.join(workspace.path, 'a'),
                  to: p.join(workspace.path, 'b'),
                  task: Future<void>.value(),
                ),
              );
            },
            child: const Text('开始'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('开始'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.widgetWithText(TextButton, '完成'), findsOneWidget);
    expect(find.textContaining(' / 6'), findsNothing,
        reason: 'M2 的 completed/total 是阶段索引，不能显示成“1 / 6”条数');
    final bar = tester.widget<PkProgressBar>(find.byType(PkProgressBar));
    expect(bar.value, 1);
    await tester.tap(find.widgetWithText(TextButton, '完成'));
    await tester.pumpAndSettle();
    expect(captured, isTrue);
  });

  // 079 复查 must-fix 1：完成那一刻 `controller.current == null`，对话框退回
  // **本地** progress；若 stage 仍是 `rebased`/`preparing`，视图的终态分支
  // 永远不命中 → 用户看到"完成 100% + 速度计算中 · 剩余时间计算中"。
  testWidgets('079：runner 路径完成态不出现“速度计算中/剩余时间计算中”',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<bool>(
              context: context,
              barrierDismissible: false,
              builder: (_) => PixivRootMoveDialog(
                from: p.join(workspace.path, 'a'),
                to: p.join(workspace.path, 'b'),
                // 只报 `rebased`（真实迁移的最后阶段，权重 0.99），然后正常返回。
                runner: ({
                  String? from,
                  String? to,
                  bool resume = false,
                  void Function(String stage)? afterStage,
                }) async {
                  afterStage?.call('rebased');
                },
              ),
            ),
            child: const Text('开始'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('开始'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.widgetWithText(TextButton, '完成'), findsOneWidget);
    expect(find.text('100%'), findsOneWidget);
    expect(find.textContaining('速度计算中'), findsNothing);
    expect(find.textContaining('剩余时间计算中'), findsNothing);
    expect(find.textContaining('计算中'), findsNothing,
        reason: '完成态任何位置都不该出现“计算中”');
    // 080 P0：完成帧的**字节行**不得再写“正在统计大小…”（M2 本地兜底 progress
    // 没有 totalBytes，旧实现落到这句），也不能写成第二个“已完成”。
    expect(find.text('正在统计大小…'), findsNothing,
        reason: '完成 100% 下面不该还在统计大小');
    expect(find.text('已完成'), findsOneWidget,
        reason: '只有速度槽位写“已完成”，字节行必须是空串');
  });

  // 同上，但走 task 注入路径（壳里 current 已为 null，本地 progress 兜底）。
  testWidgets('079：task 注入路径完成态不出现“速度计算中/剩余时间计算中”',
      (tester) async {
    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: PixivRootMoveDialog(
            from: p.join(workspace.path, 'a'),
            to: p.join(workspace.path, 'b'),
            task: gate.future,
          ),
        ),
      ),
    ));
    await tester.pump();
    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.widgetWithText(TextButton, '完成'), findsOneWidget);
    expect(find.text('100%'), findsOneWidget);
    expect(find.textContaining('速度计算中'), findsNothing);
    expect(find.textContaining('剩余时间计算中'), findsNothing);
    // 080 P0：task 注入路径与 runner 路径同一条兜底 progress（都没有 totalBytes），
    // 完成帧同样不得出现“正在统计大小…”，且“已完成”只能有一个。
    expect(find.text('正在统计大小…'), findsNothing);
    expect(find.text('已完成'), findsOneWidget);
  });

  // 077 复查 must-fix 1：task 注入路径没有 afterStage，阶段/百分比只能来自壳；
  // 必须订阅，否则停在首帧 preparing。
  testWidgets('077：task 注入运行中，壳 report 后阶段/百分比同步变化',
      (tester) async {
    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final controller = MigrationTaskController.instance;
    final handle = controller.begin(
      kind: kPixivRootMoveTaskKind,
      total: kPixivRootMoveStages.length,
      unit: MigrationUnit.stages,
    );
    addTearDown(() {
      if (controller.isRunning) controller.finish(handle.id);
    });
    // 真实路径 `resumePixivRootMove` 在 begin 后立即报一次当前阶段。
    handle.report(
      stage: 'preparing',
      completed: 0,
      total: kPixivRootMoveStages.length,
      unit: MigrationUnit.stages,
      overallFraction: 0.02,
    );

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: PixivRootMoveDialog(
            from: p.join(workspace.path, 'a'),
            to: p.join(workspace.path, 'b'),
            task: gate.future,
          ),
        ),
      ),
    ));
    await tester.pump();
    expect(find.text('正在计算文件清单'), findsOneWidget);

    handle.report(
      stage: 'copy',
      completed: 1,
      total: kPixivRootMoveStages.length,
      unit: MigrationUnit.bytes,
      processedBytes: 512,
      totalBytes: 1024,
      overallFraction: 0.48,
      currentEntry: 'data.bin',
      currentEntryBytes: 512,
      currentEntryTotalBytes: 1024,
    );
    await tester.pump();

    expect(find.text('正在复制'), findsOneWidget);
    expect(find.text('48%'), findsOneWidget);
    expect(find.text('512 B / 1.0 KB'), findsOneWidget);
    expect(find.text('data.bin'), findsNothing); // 125：条目名行已移除
    expect(
      tester.widget<PkProgressBar>(find.byType(PkProgressBar)).value,
      closeTo(0.48, 1e-9),
    );
    expect(find.textContaining(' / 6'), findsNothing,
        reason: 'showItemCount:false：阶段索引不能显示成条数');
  });
}
