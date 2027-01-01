// 四入口「收藏去向 · 两档选择器」设计预览 smoke 测试。
//
// 覆盖：初始从「在线收藏」弹出两档面板（收藏到本地 / 分享到广场）、左档确认、
// 右档新建草稿 / 并入已有草稿 → 编辑器、四入口场景切换、320 宽不溢出。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'favorite_destination_preview.dart';

Finder _k(String value) => find.byKey(ValueKey<String>(value));

Future<void> _pumpApp(
  WidgetTester tester, {
  Size size = const Size(390, 844),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(const FavoriteDestinationPreviewApp());
  await tester.pumpAndSettle();
}

String _textOf(WidgetTester tester, String key) {
  final Finder finder = _k(key);
  expect(finder, findsOneWidget, reason: '应存在 $key');
  final Widget widget = tester.widget(finder);
  if (widget is Text) return widget.data ?? widget.textSpan!.toPlainText();
  fail('$key 不是 Text（实际 ${widget.runtimeType}）');
}

Future<void> _dismissSheet(WidgetTester tester) async {
  await tester.tapAt(const Offset(10, 10));
  await tester.pumpAndSettle();
  expect(_k('share-dest-tab-local'), findsNothing, reason: '点遮罩应关闭两档面板');
}

Future<void> _switchScene(WidgetTester tester, String scene) async {
  await tester.tap(_k('favorite-destination-scene-$scene'));
  await tester.pumpAndSettle();
  expect(_k('share-dest-tab-local'), findsOneWidget, reason: '切换入口应自动打开两档面板');
}

void main() {
  testWidgets('初始从在线收藏打开两档面板：收藏到本地 / 分享到广场；左档确认', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    expect(_k('favorite-destination-page'), findsOneWidget);
    expect(_k('share-dest-tab-local'), findsOneWidget);
    expect(_k('share-dest-tab-plaza'), findsOneWidget);
    expect(find.text('收藏到本地'), findsOneWidget);
    expect(find.text('分享到广场'), findsOneWidget);
    expect(_k('share-dest-confirm-local'), findsOneWidget);
    expect(_k('share-dest-folder-想看短篇'), findsOneWidget);
    expect(_k('share-dest-confirm-plaza'), findsNothing);

    // 切到右档：草稿列表 + 底部「新建清单」入口 + 底栏「保存」。
    await tester.tap(_k('share-dest-tab-plaza'));
    await tester.pumpAndSettle();
    expect(
      _textOf(tester, 'share-dest-local-only-note'),
      '· 仅保存到本地草稿清单',
    );
    expect(find.text('先存入本地草稿，发布前不会上传'), findsNothing);
    expect(
      find.text('先选好草稿，或新建一份；点「保存」后才会存入本地草稿。'),
      findsNothing,
    );
    expect(find.text('本地分享清单草稿'), findsOneWidget);
    // 示意页注入 12 份草稿：出现搜索，列表限高且能内部滚动。
    expect(find.text('共 12 份 · 单选'), findsOneWidget);
    expect(_k('share-dest-draft-search'), findsOneWidget);
    expect(_k('share-dest-draft-list-scroll'), findsOneWidget);
    expect(
      tester.getSize(_k('share-dest-draft-list-scroll')).height,
      lessThanOrEqualTo(336.0),
    );
    expect(
      tester
          .state<ScrollableState>(
            find.descendant(
              of: _k('share-dest-draft-list-scroll'),
              matching: find.byType(Scrollable),
            ),
          )
          .position
          .maxScrollExtent,
      greaterThan(0),
    );
    expect(find.text('新建清单草稿'), findsNothing);
    expect(find.text('下一步：编辑清单'), findsNothing);
    expect(_k('share-dest-new-draft-button'), findsOneWidget);
    expect(find.text('雨天与旧书摊之间'), findsOneWidget);
    expect(find.text('下班后的三分钟散步'), findsOneWidget);
    expect(find.text('只适合在深夜看的几本'), findsOneWidget);
    expect(
      find.descendant(
        of: _k('share-dest-confirm-plaza'),
        matching: find.text('保存'),
      ),
      findsOneWidget,
    );
    expect(
      tester.widget<FilledButton>(_k('share-dest-confirm-plaza')).onPressed,
      isNull,
      reason: '右档初始未选草稿，保存应禁用',
    );
    // 底栏不等宽：新建清单 1 份、保存 2 份（宽度约 1:2）。
    expect(
      tester.getSize(_k('share-dest-new-draft-button')).width /
          tester.getSize(_k('share-dest-confirm-plaza')).width,
      closeTo(0.5, 0.03),
    );
    expect(_k('share-dest-confirm-plaza'), findsOneWidget);
    expect(_k('share-dest-folder-想看短篇'), findsNothing);
    expect(_k('share-dest-confirm-local'), findsNothing);

    // 多草稿搜索：按名称过滤；无匹配空态；清空恢复全部。
    await tester.enterText(_k('share-dest-draft-search'), '雨天');
    await tester.pumpAndSettle();
    expect(find.text('雨天与旧书摊之间'), findsOneWidget);
    expect(find.text('雨天与猫'), findsOneWidget);
    expect(find.text('下班后的三分钟散步'), findsNothing);
    expect(_k('share-dest-draft-search-clear'), findsOneWidget);
    await tester.enterText(_k('share-dest-draft-search'), '不存在的草稿');
    await tester.pumpAndSettle();
    expect(_k('share-dest-draft-search-empty'), findsOneWidget);
    expect(find.text('雨天与旧书摊之间'), findsNothing);
    expect(find.text('没有找到匹配的草稿'), findsOneWidget);
    await tester.tap(_k('share-dest-draft-search-clear'));
    await tester.pumpAndSettle();
    expect(_k('share-dest-draft-search-empty'), findsNothing);
    expect(find.text('下班后的三分钟散步'), findsOneWidget);
    expect(_k('share-dest-draft-search-clear'), findsNothing);

    // 切回左档：收藏夹选择保留；确认 → 已添加提示 + 上次去向。
    await tester.tap(_k('share-dest-tab-local'));
    await tester.pumpAndSettle();
    expect(find.text('添加到 1 个收藏夹'), findsOneWidget);
    await tester.tap(_k('share-dest-confirm-local'));
    await tester.pumpAndSettle();
    expect(_k('share-dest-tab-local'), findsNothing);
    expect(find.text('已添加 3 本到 1 个收藏夹'), findsOneWidget);
    expect(_k('favorite-destination-last-result'), findsOneWidget);
    expect(
      _textOf(tester, 'favorite-destination-last-result-text'),
      '本地收藏 · 已添加 3 本到 1 个收藏夹（想看短篇）',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('四入口切换：本地收藏 / 在线收藏 / 网络搜索 / 已下载共用两档面板', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    await _dismissSheet(tester);
    expect(_textOf(tester, 'favorite-destination-selected'), '已选 3 本');
    expect(
      find.descendant(
        of: _k('favorite-destination-context'),
        matching: find.text('在线收藏 · Pixiv'),
      ),
      findsOneWidget,
    );

    // 本地收藏。
    await _switchScene(tester, 'localFavorites');
    expect(_textOf(tester, 'favorite-destination-selected'), '已选 2 本');
    expect(
      find.descendant(
        of: _k('favorite-destination-context'),
        matching: find.text('雨天书单'),
      ),
      findsOneWidget,
    );
    expect(_k('share-dest-tab-plaza'), findsOneWidget, reason: '本地收藏也可以去清单草稿');
    await _dismissSheet(tester);

    // 网络搜索。
    await _switchScene(tester, 'networkSearch');
    expect(_textOf(tester, 'favorite-destination-selected'), '已选 2 本');
    expect(
      find.descendant(
        of: _k('favorite-destination-context'),
        matching: find.text('网络搜索结果'),
      ),
      findsOneWidget,
    );
    expect(_k('share-dest-tab-plaza'), findsOneWidget);
    await _dismissSheet(tester);

    // 已下载。
    await _switchScene(tester, 'downloaded');
    expect(_textOf(tester, 'favorite-destination-selected'), '已选 4 本');
    expect(
      find.descendant(
        of: _k('favorite-destination-context'),
        matching: find.text('已下载'),
      ),
      findsOneWidget,
    );
    expect(_k('share-dest-tab-plaza'), findsOneWidget);
    await _dismissSheet(tester);

    // 关闭后可从底栏「收藏+」重开。
    await tester.tap(_k('favorite-destination-open'));
    await tester.pumpAndSettle();
    expect(_k('share-dest-tab-local'), findsOneWidget);
    expect(_k('share-dest-confirm-local'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('右档保存：底部新建清单自动聚焦；新建 / 已有草稿保存后不进编辑器', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    await tester.tap(_k('share-dest-tab-plaza'));
    await tester.pumpAndSettle();
    expect(find.text('下一步：编辑清单'), findsNothing);
    expect(find.text('新建清单草稿'), findsNothing);
    expect(_k('share-dest-new-draft-button'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(_k('share-dest-confirm-plaza')).onPressed,
      isNull,
      reason: '右档未选草稿时保存禁用',
    );

    // 点底部「新建清单」：展开输入区、自动滚到它并聚焦输入框。
    await tester.tap(_k('share-dest-new-draft-button'));
    await tester.pumpAndSettle();
    expect(_k('share-dest-new-draft-field'), findsOneWidget);
    final Finder draftField = _k('share-dest-new-draft-field');
    final Rect fieldRect = tester.getRect(draftField);
    expect(fieldRect.top, greaterThanOrEqualTo(0.0));
    expect(fieldRect.bottom, lessThanOrEqualTo(844.0));
    final EditableText editable = tester.widget(
      find.descendant(of: draftField, matching: find.byType(EditableText)),
    );
    expect(editable.focusNode.hasFocus, isTrue, reason: '点新建应自动进入输入状态');

    // 空名报错；输入后「新建并选中」→ 待新建行 + 保存可用。
    await tester.tap(_k('share-dest-create-draft'));
    await tester.pumpAndSettle();
    expect(find.text('请输入清单名称'), findsOneWidget);
    await tester.enterText(draftField, '周末书单');
    await tester.tap(_k('share-dest-create-draft'));
    await tester.pumpAndSettle();
    expect(_k('share-dest-draft-new'), findsOneWidget);
    expect(find.text('周末书单'), findsOneWidget);
    expect(find.text('将新建 · 保存后创建'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(_k('share-dest-confirm-plaza')).onPressed,
      isNotNull,
    );
    expect(
      find.descendant(
        of: _k('share-dest-confirm-plaza'),
        matching: find.text('保存'),
      ),
      findsOneWidget,
    );

    // 保存：落草稿，不进入编辑器；上次去向更新。
    await tester.tap(_k('share-dest-confirm-plaza'));
    await tester.pumpAndSettle();
    expect(_k('share-dest-tab-plaza'), findsNothing);
    expect(find.text('已保存到新清单「周末书单」'), findsOneWidget);
    expect(
      _textOf(tester, 'favorite-destination-last-result-text'),
      '清单草稿 · 已保存到「周末书单」',
    );
    expect(find.text('编辑清单'), findsNothing);
    expect(_k('editor-title-field'), findsNothing);

    // 等 SnackBar 退场后重开：新建草稿出现在列表；选已有草稿保存。
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.tap(_k('favorite-destination-open'));
    await tester.pumpAndSettle();
    await tester.tap(_k('share-dest-tab-plaza'));
    await tester.pumpAndSettle();
    expect(find.text('周末书单'), findsOneWidget, reason: '新建草稿应进入列表');
    await tester.tap(_k('share-dest-draft-local-draft-after-work-walk'));
    await tester.pumpAndSettle();
    expect(find.text('保存'), findsOneWidget);
    await tester.tap(_k('share-dest-confirm-plaza'));
    await tester.pumpAndSettle();
    expect(_k('share-dest-tab-plaza'), findsNothing);
    expect(find.text('已保存到本地草稿「下班后的三分钟散步」'), findsOneWidget);
    expect(
      _textOf(tester, 'favorite-destination-last-result-text'),
      '清单草稿 · 已保存到「下班后的三分钟散步」',
    );
    expect(find.text('编辑清单'), findsNothing);
    expect(tester.takeException(), isNull);

    // 再开：并入后的已有草稿条数更新（5 + 3 = 8）。
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.tap(_k('favorite-destination-open'));
    await tester.pumpAndSettle();
    await tester.tap(_k('share-dest-tab-plaza'));
    await tester.pumpAndSettle();
    expect(find.textContaining('8 条 · '), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('320 宽：两档面板与四入口页面不溢出', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester, size: const Size(320, 844));
    expect(_k('share-dest-tab-local'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(_k('share-dest-tab-plaza'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await _dismissSheet(tester);
    expect(_k('favorite-destination-page'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
