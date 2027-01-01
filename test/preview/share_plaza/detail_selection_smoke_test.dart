// 广场清单详情 · 条目多选态（继承已下载 / 本地收藏列表的选择操作）smoke 测试。
//
// 覆盖：长按进入多选、点按切换、全选 / 取消全选、选择态顶栏与底栏、
// 系统返回先退多选、收藏到本地 → 两档面板、导出 / 下载占位、320 宽不溢出。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/comic_selection_frame.dart';

import 'pages/list_detail_page.dart';
import 'preview.dart';

Finder _k(String value) => find.byKey(ValueKey<String>(value));

Future<void> _pumpApp(
  WidgetTester tester, {
  Size size = const Size(390, 844),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(const SharePlazaPreviewApp());
  await tester.pumpAndSettle();
}

Future<void> _openRainyDetail(WidgetTester tester) async {
  await tester.tap(_k('share-card-allAges-rainy-rereads'));
  await tester.pumpAndSettle();
  expect(_k('detail-list-id'), findsOneWidget);
  expect(find.text('清单详情'), findsOneWidget);
  await _revealItem(tester, 0);
}

Future<void> _revealItem(WidgetTester tester, int index) async {
  final Finder target = _k('detail-item-$index');
  if (target.evaluate().isNotEmpty) {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    return;
  }
  // 懒加载回收后：首条向上找、其余向下找。
  await tester.scrollUntilVisible(
    target,
    index == 0 ? -200 : 160,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
}

Future<void> _enterSelection(WidgetTester tester, int index) async {
  await _revealItem(tester, index);
  await tester.longPress(_k('detail-item-$index'));
  await tester.pumpAndSettle();
  expect(_k('detail-selection-title'), findsOneWidget);
}

String _textOf(WidgetTester tester, String key) {
  final Finder finder = _k(key);
  expect(finder, findsOneWidget, reason: '应存在 $key');
  final Widget widget = tester.widget(finder);
  if (widget is Text) return widget.data ?? widget.textSpan!.toPlainText();
  fail('$key 不是 Text（实际 ${widget.runtimeType}）');
}

bool _frameSelected(WidgetTester tester, int index) {
  final ComicSelectionFrame frame = tester.widget<ComicSelectionFrame>(
    _k('detail-selection-wrap-$index'),
  );
  return frame.selected;
}

void main() {
  testWidgets('长按进入多选：点按切换、全选 / 取消全选、取消与返回先退多选', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    await _openRainyDetail(tester);
    // 普通态没有选择操作栏；长按前不选中。
    expect(_k('detail-selection-title'), findsNothing);
    expect(_k('detail-selection-count'), findsNothing);
    expect(_frameSelected(tester, 0), isFalse);

    // 长按第 1 条 → 进入多选并选中；复用下载 / 收藏同款选中框。
    await _enterSelection(tester, 0);
    expect(_textOf(tester, 'detail-selection-title'), '已选择 1 个项目');
    expect(_textOf(tester, 'detail-selection-count'), '已选 1 项');
    expect(_frameSelected(tester, 0), isTrue);
    expect(_frameSelected(tester, 1), isFalse);
    expect(_k('detail-selection-favorite'), findsOneWidget);
    expect(_k('detail-selection-export'), findsOneWidget);
    expect(_k('detail-selection-cancel'), findsOneWidget);
    expect(_k('detail-selection-download'), findsOneWidget);
    expect(_k('detail-selection-all'), findsOneWidget);
    expect(find.text('全选'), findsOneWidget);
    expect(_k('detail-share-button'), findsNothing);

    // 选择态点第 2 条 → 选中；再点第 1 条 → 取消。
    await _revealItem(tester, 1);
    await tester.tap(_k('detail-item-1'));
    await tester.pumpAndSettle();
    expect(_textOf(tester, 'detail-selection-title'), '已选择 2 个项目');
    expect(_textOf(tester, 'detail-selection-count'), '已选 2 项');
    expect(_frameSelected(tester, 1), isTrue);
    await _revealItem(tester, 0);
    await tester.tap(_k('detail-item-0'));
    await tester.pumpAndSettle();
    expect(_textOf(tester, 'detail-selection-title'), '已选择 1 个项目');
    expect(_frameSelected(tester, 0), isFalse);

    // 底栏「取消」退出多选，回到普通详情顶栏。
    await tester.tap(_k('detail-selection-cancel'));
    await tester.pumpAndSettle();
    expect(_k('detail-selection-title'), findsNothing);
    expect(_k('detail-share-button'), findsOneWidget);

    // 全选 → 6/6；取消全选 → 退出多选。
    await _enterSelection(tester, 0);
    await tester.tap(_k('detail-selection-all'));
    await tester.pumpAndSettle();
    expect(_textOf(tester, 'detail-selection-title'), '已选择 6 个项目');
    expect(_textOf(tester, 'detail-selection-count'), '已选 6 项');
    expect(find.text('取消全选'), findsOneWidget);
    await tester.tap(_k('detail-selection-all'));
    await tester.pumpAndSettle();
    expect(_k('detail-selection-title'), findsNothing);
    expect(_k('detail-share-button'), findsOneWidget);

    // 顶栏关闭按钮退出多选。
    await _enterSelection(tester, 0);
    await tester.tap(_k('detail-selection-close'));
    await tester.pumpAndSettle();
    expect(_k('detail-selection-title'), findsNothing);
    expect(_k('detail-share-button'), findsOneWidget);

    // 系统返回先退多选（不离开详情）；再返回才回广场。
    await _enterSelection(tester, 0);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(_k('detail-selection-title'), findsNothing);
    expect(find.byType(ListDetailPage), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ListDetailPage), findsNothing);
    expect(_k('plaza-discovery-bar'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('选择态操作：收藏到本地走两档面板并退出选择；导出 / 下载保留；草稿保存', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    await _openRainyDetail(tester);
    await _enterSelection(tester, 0);
    await _revealItem(tester, 1);
    await tester.tap(_k('detail-item-1'));
    await tester.pumpAndSettle();

    // 导出 / 下载占位：保留选择态。
    await tester.tap(_k('detail-selection-export'));
    await tester.pumpAndSettle();
    expect(find.text('预览占位：将导出所选 2 项的清单'), findsOneWidget);
    expect(_k('detail-selection-title'), findsOneWidget);
    await tester.tap(_k('detail-selection-download'));
    await tester.pumpAndSettle();
    expect(find.text('预览占位：将下载所选 2 条作品'), findsOneWidget);
    expect(_k('detail-selection-title'), findsOneWidget);

    // 收藏到本地 → 打开两档选择器（收藏到本地 / 分享到广场）。
    await tester.tap(_k('detail-selection-favorite'));
    await tester.pumpAndSettle();
    expect(_k('share-dest-tab-local'), findsOneWidget);
    expect(_k('share-dest-tab-plaza'), findsOneWidget);
    await tester.tap(_k('share-dest-confirm-local'));
    await tester.pumpAndSettle();
    expect(_k('share-dest-tab-local'), findsNothing);
    expect(find.text('已添加 2 本到 1 个收藏夹'), findsOneWidget);
    expect(_k('detail-selection-title'), findsNothing);
    expect(_k('detail-share-button'), findsOneWidget);

    // 再次多选 → 收藏 → 右档保存到已有清单草稿 → 退出选择。
    await _enterSelection(tester, 0);
    await tester.tap(_k('detail-selection-favorite'));
    await tester.pumpAndSettle();
    await tester.tap(_k('share-dest-tab-plaza'));
    await tester.pumpAndSettle();
    await tester.tap(
      _k('share-dest-draft-local-draft-rainy-bookstall'),
    );
    await tester.pumpAndSettle();
    await tester.tap(_k('share-dest-confirm-plaza'));
    await tester.pumpAndSettle();
    expect(find.text('已保存到本地草稿「雨天与旧书摊之间」'), findsOneWidget);
    expect(_k('detail-selection-title'), findsNothing);
    expect(find.text('编辑清单'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('320 宽：多选顶栏与底部操作栏不溢出', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester, size: const Size(320, 844));
    await _openRainyDetail(tester);
    await _enterSelection(tester, 0);
    expect(tester.takeException(), isNull);
    expect(tester.getSize(_k('detail-selection-close')).height,
        greaterThanOrEqualTo(48));
    await tester.tap(_k('detail-selection-all'));
    await tester.pumpAndSettle();
    expect(_textOf(tester, 'detail-selection-title'), '已选择 6 个项目');
    expect(tester.takeException(), isNull);
    await tester.tap(_k('detail-selection-cancel'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
