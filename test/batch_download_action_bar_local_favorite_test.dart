/// 118 号计划 §7 步骤 6 B：`BatchDownloadActionBar` 可选「收藏到本地」入口。
///
/// 覆盖：
/// ① 不传 `onAddToLocalFavorite` → 整块不渲染（探索两页零变化），取消/下载仍在；
/// ② 传入 → icon-only `IconButton(Icons.bookmark_add_outlined)` + tooltip；
/// ③ 未选中 / isSubmitting 禁用；`isPreparing` **不禁用**（收藏只用列表字段）；
/// ④ 点击触发回调；`addToLocalFavoriteLabel` 可自定义；
/// ⑤ 几何顺序（2026-12-19 真机反馈后）：收藏 → 导出 → 取消 → 下载（不重叠、
///    同一行）；在线搜索页不传导出 → 收藏 → 取消 → 下载；
/// ⑥ 390/360dp 在 1.0× 与 1.3× 字号下带导出 + 收藏不溢出；320dp 只要求不崩溃。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/batch_download_controls.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/network/res.dart';

/// 预先 stage 好的下载条目（不触发后台准备/旧反馈浮层）。
BatchDownloadEntry _stagedEntry(String key) => BatchDownloadEntry(
      key: key,
      title: '作品 $key',
      enqueue: () async => const Res(true),
    );

Widget _host(
  BatchDownloadSession session, {
  VoidCallback? onExportManifest,
  String exportLabel = '导出清单',
  VoidCallback? onAddToLocalFavorite,
  String addToLocalFavoriteLabel = '收藏到本地',
  double textScale = 1.0,
}) =>
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
        ),
        child: child!,
      ),
      home: Scaffold(
        bottomNavigationBar: BatchDownloadActionBar(
          session: session,
          onCancel: () {},
          onDownload: () {},
          onExportManifest: onExportManifest,
          exportLabel: exportLabel,
          onAddToLocalFavorite: onAddToLocalFavorite,
          addToLocalFavoriteLabel: addToLocalFavoriteLabel,
        ),
      ),
    );

IconButton _exportButton(WidgetTester tester) => tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.assignment_outlined),
    );

IconButton _collectButton(WidgetTester tester) => tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.bookmark_add_outlined),
    );

typedef _CollectedErrors = ({
  List<FlutterErrorDetails> overflow,
  List<FlutterErrorDetails> other,
});

/// 在指定逻辑宽度（× 800 高）下挂载带导出 + 收藏入口的操作栏，返回挂载期间
/// 的框架报错（按「RenderFlex 溢出」与「其它」分流；其它异常一律算失败）。
Future<_CollectedErrors> _mountAt(
  WidgetTester tester,
  BatchDownloadSession session,
  double width, {
  double textScale = 1.0,
  bool withLocalFavorite = true,
  bool withExport = true,
}) async {
  const double dpr = 1;
  tester.view.physicalSize = Size(width * dpr, 800 * dpr);
  tester.view.devicePixelRatio = dpr;

  final overflow = <FlutterErrorDetails>[];
  final other = <FlutterErrorDetails>[];
  final previousOnError = FlutterError.onError;
  FlutterError.onError = (details) {
    if (details.exception.toString().contains('RenderFlex overflowed')) {
      overflow.add(details);
    } else {
      other.add(details);
    }
  };
  try {
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(_host(
      session,
      onExportManifest: withExport ? () {} : null,
      onAddToLocalFavorite: withLocalFavorite ? () {} : null,
      textScale: textScale,
    ));
    await tester.pumpAndSettle();
  } finally {
    FlutterError.onError = previousOnError;
  }
  return (overflow: overflow, other: other);
}

void main() {
  testWidgets('不传 onAddToLocalFavorite 时不渲染收藏按钮（默认 null 零变化）',
      (tester) async {
    final session = BatchDownloadSession();
    session.begin();
    await tester.pumpWidget(_host(session));

    expect(find.text('已选 0 项'), findsOneWidget);
    expect(find.byIcon(Icons.bookmark_add_outlined), findsNothing,
        reason: '默认 null 时整块不渲染，探索两页不能出现入口泄漏');
    expect(find.byTooltip('收藏到本地'), findsNothing);
    expect(find.text('收藏到本地'), findsNothing);

    session.stage(_stagedEntry('comic-1'));
    await tester.pump();
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.byIcon(Icons.bookmark_add_outlined), findsNothing);
    expect(find.text('取消'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '下载'), findsOneWidget,
        reason: '收藏入口缺席不得影响既有取消/下载');

    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });

  testWidgets('传入时渲染 icon-only 按钮 + tooltip，未选中时禁用', (tester) async {
    final session = BatchDownloadSession();
    session.begin();
    await tester.pumpWidget(
        _host(session, onAddToLocalFavorite: () {}));

    expect(find.byIcon(Icons.bookmark_add_outlined), findsOneWidget);
    expect(find.byTooltip('收藏到本地'), findsOneWidget,
        reason: 'icon-only 入口靠 tooltip 暴露语义');
    expect(find.text('收藏到本地'), findsNothing,
        reason: 'icon-only 不能渲染可见文案（否则窄屏溢出）');
    expect(_collectButton(tester).onPressed, isNull,
        reason: 'selectedCount == 0 时必须禁用');

    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });

  testWidgets('有选中且未提交时可点并触发回调', (tester) async {
    final session = BatchDownloadSession();
    var collected = 0;
    session.begin();
    session.stage(_stagedEntry('comic-1'));
    await tester.pumpWidget(
        _host(session, onAddToLocalFavorite: () => collected++));

    expect(find.text('已选 1 项'), findsOneWidget);
    expect(_collectButton(tester).onPressed, isNotNull);
    await tester.tap(find.byIcon(Icons.bookmark_add_outlined));
    await tester.pump();
    expect(collected, 1, reason: '点击必须触发调用点回调');

    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });

  testWidgets('isSubmitting 时禁用，提交失败后恢复可点', (tester) async {
    final session = BatchDownloadSession();
    final pending = Completer<Res<bool>>();
    session.begin();
    session.stage(BatchDownloadEntry(
      key: 'comic-1',
      title: '作品',
      enqueue: () => pending.future,
    ));
    await tester.pumpWidget(
        _host(session, onAddToLocalFavorite: () {}));

    final submission = session.enqueueAll();
    await tester.pump();
    expect(session.isSubmitting, isTrue);
    expect(_collectButton(tester).onPressed, isNull,
        reason: 'isSubmitting 时必须禁用，避免与下载提交交错');

    pending.complete(const Res<bool>.error('加入下载队列失败'));
    await submission;
    await tester.pump();
    expect(session.isSubmitting, isFalse);
    expect(session.selectedCount, 1);
    expect(_collectButton(tester).onPressed, isNotNull,
        reason: '提交结束后恢复可点');

    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });

  testWidgets('isPreparing == true 且未提交时收藏按钮不禁用', (tester) async {
    final session = BatchDownloadSession();
    session.begin();
    final never = Completer<BatchDownloadPlan?>();
    expect(
      session.select(
        key: 'comic-1',
        title: '作品',
        prepare: (isCurrent) => never.future,
      ),
      isTrue,
    );
    await tester.pumpWidget(
        _host(session, onAddToLocalFavorite: () {}));
    await tester.pump();

    expect(session.isPreparing, isTrue,
        reason: '准备 Future 挂起 → isPreparing 应为 true');
    expect(session.isSubmitting, isFalse);
    expect(session.isResolvingSelection, isFalse);
    expect(_collectButton(tester).onPressed, isNotNull,
        reason: '收藏只用列表字段，不能因下载正在准备而禁用');

    await tester.pumpWidget(const SizedBox());
    session.cancel();
    session.dispose();
  });

  testWidgets('位置：收藏到本地 → 导出 → 取消 → 下载（不重叠、同一行）',
      (tester) async {
    final session = BatchDownloadSession();
    session.begin();
    session.stage(_stagedEntry('comic-1'));
    await tester.pumpWidget(_host(
      session,
      onExportManifest: () {},
      onAddToLocalFavorite: () {},
    ));

    final exportRect = tester.getRect(find.byTooltip('导出清单'));
    final cancelRect = tester.getRect(find.text('取消'));
    final collectRect = tester.getRect(find.byTooltip('收藏到本地'));
    final downloadRect =
        tester.getRect(find.widgetWithText(FilledButton, '下载'));

    expect(collectRect.right, lessThanOrEqualTo(exportRect.left),
        reason: '收藏到本地必须在导出清单左边（2026-12-19 用户反馈指定的位置）');
    expect(exportRect.right, lessThanOrEqualTo(cancelRect.left),
        reason: '导出在取消之前（既有顺序不变）');
    expect(cancelRect.right, lessThanOrEqualTo(downloadRect.left),
        reason: '取消在下载之前（既有顺序不变）');
    expect(exportRect.right, lessThanOrEqualTo(downloadRect.left));
    expect(
      (collectRect.center.dy - cancelRect.center.dy).abs(),
      lessThanOrEqualTo(8),
      reason: '收藏、取消与下载必须在同一行',
    );
    expect(
      (exportRect.center.dy - collectRect.center.dy).abs(),
      lessThanOrEqualTo(8),
      reason: '导出与收藏到本地必须在同一行',
    );

    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });

  testWidgets('在线搜索页不传导出：收藏到本地 → 取消 → 下载（在取消左边）',
      (tester) async {
    final session = BatchDownloadSession();
    session.begin();
    session.stage(_stagedEntry('comic-1'));
    await tester.pumpWidget(_host(
      session,
      onAddToLocalFavorite: () {},
    ));

    final collectRect = tester.getRect(find.byTooltip('收藏到本地'));
    final cancelRect = tester.getRect(find.text('取消'));
    final downloadRect =
        tester.getRect(find.widgetWithText(FilledButton, '下载'));

    expect(find.byTooltip('导出清单'), findsNothing,
        reason: '在线搜索页没有导出按钮');
    expect(collectRect.right, lessThanOrEqualTo(cancelRect.left),
        reason: '没有导出按钮时收藏到本地直接排在取消左边');
    expect(cancelRect.right, lessThanOrEqualTo(downloadRect.left),
        reason: '取消 → 下载 的既有顺序不变');
    expect(
      (collectRect.center.dy - cancelRect.center.dy).abs(),
      lessThanOrEqualTo(8),
      reason: '收藏到本地与取消必须在同一行',
    );

    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });

  testWidgets('390/360dp × 1.0×/1.3× 字号，带导出 + 收藏不溢出', (tester) async {
    addTearDown(tester.view.reset);

    final session = BatchDownloadSession();
    addTearDown(session.dispose);
    session.begin();
    session.stage(_stagedEntry('comic-1'));

    for (final width in <double>[390, 360]) {
      for (final scale in <double>[1.0, 1.3]) {
        final errors =
            await _mountAt(tester, session, width, textScale: scale);
        expect(errors.overflow, isEmpty,
            reason: '${width}dp × $scale倍字号 带导出+收藏时不得 RenderFlex overflow');
        expect(errors.other, isEmpty,
            reason: '${width}dp × $scale倍字号 不得有溢出以外的框架异常');
        expect(tester.takeException(), isNull,
            reason: '${width}dp × $scale倍字号 不得有绕过 onError 的异常');
        expect(find.text('已选 1 项'), findsOneWidget,
            reason: '${width}dp × $scale倍字号 计数文本仍须存在');
        expect(find.byTooltip('收藏到本地'), findsOneWidget);
        expect(_collectButton(tester).onPressed, isNotNull,
            reason: '${width}dp × $scale倍字号 收藏按钮仍须可点');
        expect(find.byTooltip('导出清单'), findsOneWidget);
        expect(_exportButton(tester).onPressed, isNotNull);
      }
    }
  });

  testWidgets('只有导出（无收藏）时 390/360dp 仍不溢出（旧断言回归）', (tester) async {
    addTearDown(tester.view.reset);

    final session = BatchDownloadSession();
    addTearDown(session.dispose);
    session.begin();
    session.stage(_stagedEntry('comic-1'));

    for (final width in <double>[390, 360]) {
      final errors = await _mountAt(tester, session, width,
          withExport: true, withLocalFavorite: false);
      expect(errors.overflow, isEmpty,
          reason: '${width}dp 只有导出入口时不得溢出');
      expect(errors.other, isEmpty);
      expect(tester.takeException(), isNull);
      expect(find.byIcon(Icons.bookmark_add_outlined), findsNothing,
          reason: '不传收藏回调时不能出现收藏按钮');
    }
  });

  testWidgets('320dp 极端小屏：至少不崩溃（溢出只记录、不固化为通过预期）',
      (tester) async {
    addTearDown(tester.view.reset);

    final session = BatchDownloadSession();
    addTearDown(session.dispose);
    session.begin();
    session.stage(_stagedEntry('comic-1'));

    final errors = await _mountAt(tester, session, 320);
    // 320dp 的 RenderFlex overflow 是已知极端小屏限制（真实页面同样窄），
    // 这里不断言为 0；只保证没有溢出以外的异常、底栏正常挂载。
    // ignore: avoid_print
    print('118-B 320dp overflow count = ${errors.overflow.length}');
    expect(errors.other, isEmpty,
        reason: '320dp 只容忍已知的 RenderFlex overflow，其它异常视为崩溃');
    expect(tester.takeException(), isNull);
    expect(find.byType(BatchDownloadActionBar), findsOneWidget);
    expect(find.byTooltip('收藏到本地'), findsOneWidget);
  });

  testWidgets('addToLocalFavoriteLabel 可自定义（tooltip 文案）', (tester) async {
    final session = BatchDownloadSession();
    session.begin();
    await tester.pumpWidget(_host(
      session,
      onAddToLocalFavorite: () {},
      addToLocalFavoriteLabel: '加入本地收藏',
    ));

    expect(find.byTooltip('加入本地收藏'), findsOneWidget);
    expect(find.byTooltip('收藏到本地'), findsNothing);
    expect(find.text('加入本地收藏'), findsNothing,
        reason: '自定义文案也只作为 tooltip，不渲染可见文字');

    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });

  testWidgets('收藏按钮排在导出、取消之前且不拦截取消/下载回调', (tester) async {
    final session = BatchDownloadSession();
    var cancelled = 0;
    var downloaded = 0;
    var collected = 0;
    session.begin();
    session.stage(_stagedEntry('comic-1'));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        bottomNavigationBar: BatchDownloadActionBar(
          session: session,
          onCancel: () => cancelled++,
          onDownload: () => downloaded++,
          onExportManifest: () {},
          onAddToLocalFavorite: () => collected++,
        ),
      ),
    ));

    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, '下载'));
    await tester.pump();
    await tester.tap(find.widgetWithIcon(IconButton, Icons.bookmark_add_outlined));
    await tester.pump();
    expect(cancelled, 1);
    expect(downloaded, 1);
    expect(collected, 1, reason: '三个按钮各走各的回调，互不干扰');

    // 让提交反馈的收尾动画结束。
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });
}
