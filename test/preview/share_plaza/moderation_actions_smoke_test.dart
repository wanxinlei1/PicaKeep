// 管理员整改 / 举报 / 置顶推荐 / 第 4 状态「不显示」的专项 smoke 测试。
//
// 所有状态都在会话内 ModerationStore；每个用例前后 reset。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'mock_data.dart';
import 'moderation_store.dart';
import 'models.dart';
import 'notification_store.dart';
import 'pages/list_detail_page.dart';
import 'pages/list_rectify_page.dart';
import 'pages/list_report_page.dart';
import 'plaza_discovery.dart';
import 'tokens.dart';

Finder _k(String value) => find.byKey(ValueKey<String>(value));

Future<void> _pumpDetail(
  WidgetTester tester,
  String listId, {
  Size size = const Size(390, 844),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final ShareList list = SharePlazaMock.byId(listId)!;
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildSharePlazaTheme(Brightness.light),
      home: ListDetailPage(list: list, shelf: ShareShelf.allAges),
    ),
  );
  await tester.pumpAndSettle();
  expect(find.text('清单详情'), findsOneWidget);
}

/// 新页面是 ListView（懒构建）：目标未构建时先往下滚，再 ensureVisible。
Future<void> _reveal(WidgetTester tester, Finder target) async {
  if (target.evaluate().isEmpty) {
    final Finder scrollable = find.byType(Scrollable).first;
    for (int i = 0; i < 10 && target.evaluate().isEmpty; i++) {
      await tester.drag(scrollable, const Offset(0, -220));
      await tester.pumpAndSettle();
    }
  }
  expect(target, findsOneWidget);
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final Finder finder = _k(key);
  await _reveal(tester, finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    ModerationStore.instance.reset();
    PlazaNotificationStore.instance.reset();
  });
  tearDown(() {
    ModerationStore.instance.reset();
    PlazaNotificationStore.instance.reset();
  });

  testWidgets('详情顶栏：管理员看到整改 + 举报；自己的清单不显示举报；320 不溢出', (
    WidgetTester tester,
  ) async {
    await _pumpDetail(tester, 'rainy-rereads');
    expect(_k('detail-rectify-button'), findsOneWidget);
    expect(_k('detail-report-button'), findsOneWidget);
    expect(_k('detail-share-button'), findsOneWidget);

    // 320 宽：顶栏仍放得下（不溢出）。
    tester.view.physicalSize = const Size(320, 844);
    await tester.pumpAndSettle();
    expect(_k('detail-rectify-button'), findsOneWidget);
    expect(_k('detail-report-button'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 自己的清单：不显示举报，但管理员仍可整改。
    await _pumpDetail(tester, 'after-work-light');
    expect(_k('detail-rectify-button'), findsOneWidget);
    expect(_k('detail-report-button'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('举报清单：理由必填；提交后进入待处理举报，详情给提示', (
    WidgetTester tester,
  ) async {
    final ModerationStore store = ModerationStore.instance;
    final int before = store.pendingReportCount;
    await _pumpDetail(tester, 'rainy-rereads');
    await tester.tap(_k('detail-report-button'));
    await tester.pumpAndSettle();
    expect(find.byType(ListReportPage), findsOneWidget);
    expect(find.text('举报清单'), findsOneWidget);

    // 空理由不能提交。
    await tester.tap(_k('report-submit'));
    await tester.pumpAndSettle();
    await _reveal(tester, _k('report-reason-field'));
    expect(find.text('请填写举报理由'), findsOneWidget);
    expect(store.pendingReportCount, before);

    // 可以点常用理由（会填进输入框），再提交。
    await tester.enterText(_k('report-reason-field'), '请核对：清单描述与内容不符');
    await tester.pumpAndSettle();
    expect(find.text('请填写举报理由'), findsNothing);
    await tester.tap(_k('report-submit'));
    await tester.pumpAndSettle();

    expect(find.byType(ListReportPage), findsNothing);
    expect(find.text('举报已提交，等待管理员处理'), findsOneWidget);
    expect(store.pendingReportCount, before + 1);
    final ModerationReport report = store.pendingReports.last;
    expect(report.targetType, ModerationTargetType.list);
    expect(report.listId, 'rainy-rereads');
    expect(report.reason, '请核对：清单描述与内容不符');
    expect(report.reporterName, SharePlazaMock.currentUser.nickname);
    expect(report.timeLabel, '刚刚');
    expect(tester.takeException(), isNull);
  });

  testWidgets('整改清单：理由必填；置顶 / 推荐生效，不显示后可恢复；第 4 状态生效', (
    WidgetTester tester,
  ) async {
    final ModerationStore store = ModerationStore.instance;
    final ShareList rainy = SharePlazaMock.byId('rainy-rereads')!;
    await _pumpDetail(tester, 'rainy-rereads');
    await tester.tap(_k('detail-rectify-button'));
    await tester.pumpAndSettle();
    expect(find.byType(ListRectifyPage), findsOneWidget);

    // 空理由不能提交。
    await tester.tap(_k('rectify-submit'));
    await tester.pumpAndSettle();
    await _reveal(tester, _k('rectify-reason-field'));
    expect(find.text('请填写整改理由'), findsOneWidget);
    expect(store.rectificationNoticeFor(rainy.id), isNull);
    expect(store.isListPinned(rainy.id), isFalse);

    // 打开置顶 / 推荐，写理由并提交。
    await _tapKey(tester, 'rectify-pin-switch');
    await _tapKey(tester, 'rectify-recommend-switch');
    await _reveal(tester, _k('rectify-reason-field'));
    await tester.enterText(
      _k('rectify-reason-field'),
      '请核对标签与封面，按要求整改',
    );
    await tester.pumpAndSettle();
    await tester.tap(_k('rectify-submit'));
    await tester.pumpAndSettle();

    expect(find.byType(ListRectifyPage), findsNothing);
    expect(store.isListPinned(rainy.id), isTrue);
    expect(store.isListRecommended(rainy.id), isTrue);
    expect(
      store.rectificationNoticeFor(rainy.id)?.action,
      ListRectificationAction.requestFix,
    );
    expect(store.rectificationNoticeFor(rainy.id)?.reason, '请核对标签与封面，按要求整改');
    expect(_k('list-pinned-badge-${rainy.id}'), findsOneWidget);
    expect(_k('list-recommended-badge-${rainy.id}'), findsOneWidget);
    expect(find.text('已向作者发出整改通知'), findsOneWidget);

    // 等提示消失后再进入下一步。
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();

    // 重新进入整改：设为不显示（第 4 状态）。
    await tester.tap(_k('detail-rectify-button'));
    await tester.pumpAndSettle();
    await _tapKey(tester, 'rectify-action-hide');
    await _reveal(tester, _k('rectify-reason-field'));
    await tester.enterText(_k('rectify-reason-field'), '含不适合公开展示的内容');
    await tester.pumpAndSettle();
    await tester.tap(_k('rectify-submit'));
    await tester.pumpAndSettle();

    expect(store.isListRemoved(rainy.id), isTrue);
    expect(store.effectiveTypeFor(rainy), ShareListType.hidden);
    expect(ShareListType.hidden.code, 4);
    expect(ShareListType.hidden.label, '不显示');
    expect(_k('detail-removed-notice'), findsOneWidget);
    expect(find.text('已设为不显示，并记录处理理由'), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();

    // 管理员在“不显示”的详情仍可整改 → 恢复显示。
    await tester.tap(_k('detail-rectify-button'));
    await tester.pumpAndSettle();
    expect(_k('rectify-hidden-hint'), findsOneWidget);
    await _reveal(tester, _k('rectify-reason-field'));
    await tester.enterText(_k('rectify-reason-field'), '复核完成，恢复显示');
    await tester.pumpAndSettle();
    await tester.tap(_k('rectify-submit'));
    await tester.pumpAndSettle();

    expect(store.isListRemoved(rainy.id), isFalse);
    expect(store.effectiveTypeFor(rainy), ShareListType.allAges);
    expect(_k('detail-removed-notice'), findsNothing);
    expect(find.text('清单详情'), findsOneWidget);
    expect(_k('list-pinned-badge-${rainy.id}'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('置顶 / 推荐：feed 排序置顶最前、其次推荐，其余保持原顺序', () {
    final ModerationStore store = ModerationStore.instance;
    final List<ShareList> before = plazaListsForDiscovery(
      ShareShelf.allAges,
      const PlazaDiscoveryFilter(),
    );
    expect(
        before.any((ShareList list) => list.id == 'book-fair-eight'), isTrue);
    expect(
      before.any((ShareList list) => list.id == 'goodbye-letters'),
      isTrue,
    );

    store.setListPinned('book-fair-eight', true);
    store.setListRecommended('goodbye-letters', true);
    final List<ShareList> after = plazaListsForDiscovery(
      ShareShelf.allAges,
      const PlazaDiscoveryFilter(),
    );
    expect(after.first.id, 'book-fair-eight');
    expect(after[1].id, 'goodbye-letters');
    expect(after.length, before.length);
    final List<String> restIds =
        after.skip(2).map((ShareList list) => list.id).toList();
    final List<String> expectedRest = before
        .where(
          (ShareList list) =>
              list.id != 'book-fair-eight' && list.id != 'goodbye-letters',
        )
        .map((ShareList list) => list.id)
        .toList();
    expect(restIds, expectedRest);

    // 隐藏 / 不显示后，不再出现在 feed。
    store.removeList(SharePlazaMock.byId('book-fair-eight')!, '测试下架');
    final List<ShareList> afterHide = plazaListsForDiscovery(
      ShareShelf.allAges,
      const PlazaDiscoveryFilter(),
    );
    expect(
      afterHide.any((ShareList list) => list.id == 'book-fair-eight'),
      isFalse,
    );
    expect(
      afterHide.any((ShareList list) => list.id == 'goodbye-letters'),
      isTrue,
    );
    // 举报被处理：不再待处理。
    expect(
      ModerationStore.instance.pendingReports.any(
        (ModerationReport report) => report.listId == 'book-fair-eight',
      ),
      isFalse,
    );
  });
}
