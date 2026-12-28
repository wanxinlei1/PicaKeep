/// 26 号计划 F6 / C5：`BatchDownloadActionBar` 可选「导出清单」入口的组件级验收。
///
/// 只验证 C1 新增的可选参数契约与 C5 的 icon-only 兜底（不碰任何页面）：
/// ① 不传 `onExportManifest`（默认 null）→ 整块不渲染，已有选中项时也不出现。
///    这是「4 页 5 处零变化」的机制证据：入口由可选参数控制，默认调用点不受影响。
/// ② 传入 → 渲染 icon-only `IconButton`；`selectedCount == 0` / `isSubmitting` 时
///    禁用；有选中且未提交时可点并触发回调；`exportLabel` 成为 tooltip。
/// ③ 入口位于「取消」之前，布局顺序与计划一致：
///    `已选 N 项 → Spacer → [导出] + 4 → 取消 → 8 → 下载`。
/// ④ 溢出回归（C5 的触发条件）：390dp / 360dp 有导出入口时不得出现
///    `RenderFlex overflowed`；320dp 是极端小屏，只要求「不崩溃」，其溢出记为
///    已知限制（见用例内注释）、**不**固化成通过预期。
///
/// 为什么入口必须是 icon-only：F6 实测 `TextButton.icon`（图标 + 「导出清单」）
/// 在 1 倍字号下 390dp 就溢出 30px（360dp 60px、320dp 100px），放大字号更甚；
/// C5 改用 `IconButton` + tooltip，把宽度压到单个可点区域，同时保留禁用语义与
/// 可达性说明（icon-only 没有可见文案，tooltip 是唯一的语义来源）。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/batch_download_controls.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/network/res.dart';

/// 预先 stage 好的下载条目。
///
/// 走 `stage()` 而不是 `select()`：不触发后台准备，因此不会弹「正在准备下载…」
/// 的全局反馈浮层，页面级断言只受操作栏自身影响。
BatchDownloadEntry _stagedEntry(String key) => BatchDownloadEntry(
      key: key,
      title: '作品 $key',
      enqueue: () async => const Res(true),
    );

/// 把操作栏挂到 `Scaffold.bottomNavigationBar`（与真实页面的挂载方式一致）。
Widget _host(
  BatchDownloadSession session, {
  VoidCallback? onExportManifest,
  String exportLabel = '导出清单',
}) =>
    MaterialApp(
      home: Scaffold(
        bottomNavigationBar: BatchDownloadActionBar(
          session: session,
          onCancel: () {},
          onDownload: () {},
          onExportManifest: onExportManifest,
          exportLabel: exportLabel,
        ),
      ),
    );

/// 取「导出清单」入口（C5 起为 icon-only `IconButton`）。
IconButton _exportButton(WidgetTester tester) => tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.assignment_outlined),
    );

/// icon-only 入口没有可见文案，tooltip 是唯一的语义来源（可达性要求）。
Finder _exportTooltip([String label = '导出清单']) => find.byTooltip(label);

/// 一次挂载期间收集到的框架报错（按「RenderFlex 溢出」与「其它」分流）。
typedef _CollectedErrors = ({
  List<FlutterErrorDetails> overflow,
  List<FlutterErrorDetails> other,
});

/// 在指定逻辑宽度（× 800 高）下挂载「已选中 + 有导出入口」的操作栏，
/// 返回挂载期间的框架报错。
///
/// 为什么要接管 `FlutterError.onError`：320dp 允许 RenderFlex 溢出，而溢出是经
/// `FlutterError.reportError` 报出的——交给测试框架会直接判失败，没法把「已知
/// 限制」和「真的崩溃」分开断言。这里按错误文本分流：调用方对 `overflow` 按
/// 宽度区别对待、对 `other` 一律要求为空，因此**没有**吞错——非溢出异常仍会失败。
///
/// 必须在 `finally` 里还原 `FlutterError.onError`：flutter_test 在卸载时会断言
/// 「测试改写了 onError 却没还原」，且未还原时后续异常不会被测试框架注意到。
/// 接管期间测试框架拿不到 pending exception，`takeException()` 只剩「绕过
/// `onError` 的异常」这一路可抓，真正的判据仍是上面两份收集列表。
Future<_CollectedErrors> _mountAt(
  WidgetTester tester,
  BatchDownloadSession session,
  double width,
) async {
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
    // 先卸载上一档的树，保证每次挂载都从干净状态开始（不继承上一档的布局/报错）。
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(_host(session, onExportManifest: () {}));
    await tester.pumpAndSettle();
  } finally {
    FlutterError.onError = previousOnError;
  }
  return (overflow: overflow, other: other);
}

void main() {
  testWidgets('不传 onExportManifest 时不渲染导出清单按钮', (tester) async {
    final session = BatchDownloadSession();
    session.begin();
    await tester.pumpWidget(_host(session));

    expect(find.text('已选 0 项'), findsOneWidget);
    expect(_exportTooltip(), findsNothing,
        reason: '默认 null 时必须整块不渲染，4 页 5 处的共用底栏不能出现入口泄漏');
    expect(find.byIcon(Icons.assignment_outlined), findsNothing,
        reason: '不传回调时连图标也不能出现');

    // 有选中项时同样不出现：未传回调就与旧行为完全一致。
    session.stage(_stagedEntry('comic-1'));
    await tester.pump();
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(_exportTooltip(), findsNothing,
        reason: '可选参数缺席时，选中 N 项也不能带出导出入口');
    expect(find.text('取消'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '下载'), findsOneWidget,
        reason: '导出入口的缺席不得影响既有取消/下载操作');

    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });

  testWidgets('传入 onExportManifest 时渲染按钮，未选中时禁用', (tester) async {
    final session = BatchDownloadSession();
    session.begin();
    await tester.pumpWidget(_host(session, onExportManifest: () {}));

    expect(_exportTooltip(), findsOneWidget,
        reason: 'icon-only 入口必须靠 tooltip 暴露「导出清单」语义（可达性）');
    expect(find.text('导出清单'), findsNothing,
        reason: 'C5 起入口是 icon-only，不能再渲染可见文案（否则窄屏重新溢出）');
    expect(_exportButton(tester).onPressed, isNull,
        reason: 'selectedCount == 0 时导出按钮必须禁用（与下载按钮同口径）');

    // tooltip 文案由 exportLabel 决定；组件本身不依赖 `.tl`，调用点可换标题。
    await tester.pumpWidget(
        _host(session, onExportManifest: () {}, exportLabel: '导出漫画清单'));
    expect(_exportTooltip('导出漫画清单'), findsOneWidget);
    expect(_exportTooltip(), findsNothing);
    expect(_exportButton(tester).onPressed, isNull,
        reason: '未选中时禁用与文案无关');

    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });

  testWidgets('有选中项且未提交时导出按钮可点并触发回调', (tester) async {
    final session = BatchDownloadSession();
    var exported = 0;
    session.begin();
    session.stage(_stagedEntry('comic-1'));
    await tester.pumpWidget(_host(session, onExportManifest: () => exported++));

    expect(find.text('已选 1 项'), findsOneWidget);
    expect(session.isSubmitting, isFalse);
    expect(_exportButton(tester).onPressed, isNotNull,
        reason: '有选中且 isSubmitting == false 时必须可点');

    await tester.tap(find.byIcon(Icons.assignment_outlined));
    await tester.pump();
    expect(exported, 1, reason: '点击必须把回调交给调用点');

    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });

  testWidgets('导出清单按钮位于取消按钮之前', (tester) async {
    final session = BatchDownloadSession();
    session.begin();
    session.stage(_stagedEntry('comic-1'));
    await tester.pumpWidget(_host(session, onExportManifest: () {}));

    final exportLeft = tester.getTopLeft(find.byType(IconButton)).dx;
    final exportRight = tester.getRect(find.byType(IconButton)).right;
    final cancelLeft = tester.getTopLeft(find.text('取消')).dx;
    final downloadLeft = tester.getTopLeft(find.text('下载')).dx;

    expect(exportLeft, lessThan(cancelLeft),
        reason: '计划布局：已选计数 → Spacer → [导出] + 4 → 取消 → 8 → 下载');
    expect(exportRight, lessThanOrEqualTo(cancelLeft),
        reason: '导出入口不得压到「取消」按钮');
    expect(cancelLeft, lessThan(downloadLeft),
        reason: '既有顺序（取消 → 下载）不得被导出入口打乱');

    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });

  testWidgets('提交中禁用导出按钮，提交失败后恢复可点', (tester) async {
    final session = BatchDownloadSession();
    final pending = Completer<Res<bool>>();
    session.begin();
    session.stage(BatchDownloadEntry(
      key: 'comic-1',
      title: '作品',
      enqueue: () => pending.future,
    ));
    await tester.pumpWidget(_host(session, onExportManifest: () {}));

    final submission = session.enqueueAll();
    await tester.pump();
    expect(session.isSubmitting, isTrue);
    expect(_exportButton(tester).onPressed, isNull,
        reason: 'isSubmitting == true 时导出按钮必须禁用');

    // 提交失败 → 条目保留（selectedCount 仍为 1）且 isSubmitting 复位。
    pending.complete(const Res<bool>.error('加入下载队列失败'));
    await submission;
    await tester.pump();
    expect(session.isSubmitting, isFalse);
    expect(session.selectedCount, 1);
    expect(_exportButton(tester).onPressed, isNotNull,
        reason: '提交结束后（有选中、未提交）导出按钮应恢复可点');

    // 让提交中的全局反馈浮层退出动画走完，避免残留计时器/动画。
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });

  // ── C5 溢出回归（计划 §7 C5 / §10 R1） ─────────────────────────────────
  testWidgets('icon-only 后 390/360dp 不溢出，320dp 仅要求不崩溃', (tester) async {
    addTearDown(tester.view.reset);

    final session = BatchDownloadSession();
    addTearDown(session.dispose);
    session.begin();
    session.stage(_stagedEntry('comic-1'));

    // 常规手机宽度：必须真的不溢出。这是 C5 的核心验收——F6 在文字版入口下
    // 390dp 就已溢出 30px，改 icon-only 后这两档必须回到「无 RenderFlex 溢出」。
    for (final width in <double>[390, 360]) {
      final errors = await _mountAt(tester, session, width);
      expect(errors.overflow, isEmpty,
          reason: '${width}dp 有导出入口时底栏不得 RenderFlex overflow（C5 验收）');
      expect(errors.other, isEmpty, reason: '${width}dp 不得有溢出以外的框架异常');
      expect(tester.takeException(), isNull,
          reason: '${width}dp 不得有绕过 onError 收集的异常');
      expect(_exportTooltip(), findsOneWidget,
          reason: '${width}dp 下 icon-only 入口仍须渲染并保留 tooltip');
      expect(_exportButton(tester).onPressed, isNotNull,
          reason: '${width}dp 下有选中项时导出入口仍可点');
    }

    // 320dp：极端小屏，只要求「不崩溃」。icon-only 已把入口压到 48dp，但
    // 「已选 N 项 + 取消 + 下载」本身在该宽度下仍放不下——实测 1 倍字号下仍溢出
    // 34px（改 icon-only 前是 100px）。本轮把它记为已知限制，**不**断言为通过；
    // 只有溢出以外的异常才算失败，避免「允许溢出」顺手吞掉真正的崩溃。
    final small = await _mountAt(tester, session, 320);
    expect(small.other, isEmpty,
        reason: '320dp 只容忍已知的 RenderFlex overflow，其它异常视为崩溃');
    expect(tester.takeException(), isNull,
        reason: '320dp 不得有绕过 onError 收集的异常（挂载本身必须成功）');
    expect(find.byType(IconButton), findsOneWidget,
        reason: '320dp 下底栏仍须正常挂载（不崩溃）');
    expect(_exportTooltip(), findsOneWidget,
        reason: '320dp 下 icon-only 入口仍须保留 tooltip 语义');
  });
}