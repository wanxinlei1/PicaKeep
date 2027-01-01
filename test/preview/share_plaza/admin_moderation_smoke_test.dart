// 分享清单广场 · 管理页 / 红色公开提示 / 广场设置联动 的专项 smoke 测试。
//
// 覆盖 design-qa 交付时未覆盖的新功能：
// * 侧栏管理员入口 → 管理页三栏（举报 / 已下架 / 被封禁）；
// * 举报 → 下架（带管理员备注）→ 已下架列表 → 清单详情红色提示 → 恢复；
// * 举报用户 → 封禁（带备注）→ 用户页红色提示 → 解封；
// * 设置页 R18 开关与作品标签行数（3 / 不限）对广场和详情的联动。
//
// 所有管理状态都是 ModerationStore 的会话内内存态；每个用例前后 reset。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'mock_data.dart';
import 'moderation_store.dart';
import 'models.dart';
import 'pages/list_detail_page.dart';
import 'preview.dart';
import 'widgets/share_item_tile.dart';

const ValueKey<String> _titleKey = ValueKey<String>('plaza-title');
const ValueKey<String> _adminPageKey = ValueKey<String>('admin-page');
const ValueKey<String> _detailRemovedKey = ValueKey<String>(
  'detail-removed-notice',
);
const ValueKey<String> _userBannedKey = ValueKey<String>(
  'user-profile-banned-notice',
);

ValueKey<String> _k(String value) => ValueKey<String>(value);

Future<void> _pumpApp(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(const SharePlazaPreviewApp());
  await tester.pumpAndSettle();
}

Finder _adminScrollable() => find
    .descendant(
      of: find.byKey(_adminPageKey),
      matching: find.byType(Scrollable),
    )
    .first;

Future<void> _adminTop(WidgetTester tester) async {
  final ScrollableState state = tester.state<ScrollableState>(
    _adminScrollable(),
  );
  if (state.position.pixels != 0) {
    state.position.jumpTo(0);
    await tester.pumpAndSettle();
  }
}

/// 管理页是普通 ListView（懒构建）：目标没被构建时先向下拖，再 ensureVisible。
Future<void> _adminReveal(WidgetTester tester, Finder target) async {
  for (int i = 0; i < 10 && target.evaluate().isEmpty; i++) {
    await tester.drag(_adminScrollable(), const Offset(0, -240));
    await tester.pumpAndSettle();
  }
  expect(target, findsOneWidget, reason: '管理页应能找到目标');
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
}

Future<void> _openAdmin(WidgetTester tester) async {
  await tester.tap(find.byKey(_titleKey));
  await tester.pumpAndSettle();
  final Finder entry = find.byKey(_k('plaza-drawer-admin'));
  expect(entry, findsOneWidget, reason: '管理员当前用户应能看到侧栏管理入口');
  await tester.ensureVisible(entry);
  await tester.pumpAndSettle();
  await tester.tap(entry);
  await tester.pumpAndSettle();
  expect(find.byKey(_adminPageKey), findsOneWidget);
}

Future<void> _openSettings(WidgetTester tester) async {
  await tester.tap(find.byKey(_k('plaza-settings-button')));
  await tester.pumpAndSettle();
  expect(find.byKey(_k('plaza-settings-page')), findsOneWidget);
}

Future<void> _confirmNote(WidgetTester tester, String note) async {
  expect(find.byKey(_k('admin-note-dialog')), findsOneWidget);
  await tester.enterText(find.byKey(_k('admin-note-field')), note);
  await tester.pump();
  await tester.tap(find.byKey(_k('admin-note-confirm')));
  await tester.pumpAndSettle();
  expect(find.byKey(_k('admin-note-dialog')), findsNothing);
}

Future<void> _scrollDetailToFirstItem(WidgetTester tester) async {
  final Finder scrollable = find
      .descendant(
        of: find.byType(ListDetailPage),
        matching: find.byType(Scrollable),
      )
      .first;
  await tester.scrollUntilVisible(
    find.byKey(_k('detail-item-0')),
    200,
    scrollable: scrollable,
  );
  await tester.pumpAndSettle();
}

void main() {
  setUp(ModerationStore.instance.reset);
  tearDown(ModerationStore.instance.reset);

  testWidgets('侧栏管理员入口 → 管理页三栏与种子举报', (WidgetTester tester) async {
    await _pumpApp(tester);
    expect(ModerationStore.instance.pendingReportCount, 3);

    await _openAdmin(tester);
    expect(find.byKey(_k('admin-header-badge')), findsOneWidget);
    expect(find.byKey(_k('admin-report-report-1')), findsOneWidget);
    expect(find.byKey(_k('admin-report-action-report-1')), findsOneWidget);
    expect(find.byKey(_k('admin-report-ignore-report-1')), findsOneWidget);

    await _adminTop(tester);
    await tester.tap(find.byKey(_k('admin-tab-removed')));
    await tester.pumpAndSettle();
    expect(find.byKey(_k('admin-removed-empty')), findsOneWidget);

    await tester.tap(find.byKey(_k('admin-tab-banned')));
    await tester.pumpAndSettle();
    expect(find.byKey(_k('admin-banned-empty')), findsOneWidget);

    await tester.tap(find.byKey(_k('admin-tab-reports')));
    await tester.pumpAndSettle();
    expect(find.byKey(_k('admin-report-report-1')), findsOneWidget);

    await _adminTop(tester);
    await tester.tap(find.byKey(_k('admin-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(_k('feed-allAges')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('下架清单：备注 → 已下架 → 详情红色提示 → 恢复展示', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    await _openAdmin(tester);

    await _adminReveal(tester, find.byKey(_k('admin-report-action-report-1')));
    await tester.tap(find.byKey(_k('admin-report-action-report-1')));
    await tester.pumpAndSettle();
    await _confirmNote(tester, '含不适内容，先下架复核');

    expect(
      ModerationStore.instance.removedListFor('late-night-pages')?.note,
      '含不适内容，先下架复核',
    );
    expect(ModerationStore.instance.pendingReportCount, 2);
    expect(find.byKey(_k('admin-report-report-1')), findsNothing);

    final ShareList removedList = SharePlazaMock.byId('late-night-pages')!;
    expect(
      SharePlazaMock.visibleOn(ShareShelf.allAges)
          .where(ModerationStore.instance.isListPubliclyVisible)
          .map((ShareList list) => list.id),
      isNot(contains('late-night-pages')),
    );

    await _adminTop(tester);
    await tester.tap(find.byKey(_k('admin-tab-removed')));
    await tester.pumpAndSettle();
    await _adminReveal(
      tester,
      find.byKey(_k('admin-removed-late-night-pages')),
    );
    expect(
      find.text('管理员备注：含不适内容，先下架复核'),
      findsOneWidget,
    );

    await tester.tap(find.byKey(_k('admin-removed-view-late-night-pages')));
    await tester.pumpAndSettle();
    expect(find.byKey(_detailRemovedKey), findsOneWidget);
    expect(find.text('该清单已被下架'), findsOneWidget);
    expect(
      find.text('管理员备注：含不适内容，先下架复核'),
      findsOneWidget,
    );
    expect(find.byKey(_k('detail-item-0')), findsNothing);
    expect(find.byKey(_k('detail-edit-fab')), findsNothing);

    await tester.tap(find.byTooltip('返回广场'));
    await tester.pumpAndSettle();
    expect(find.byKey(_adminPageKey), findsOneWidget);
    await _adminReveal(
      tester,
      find.byKey(_k('admin-removed-restore-late-night-pages')),
    );
    await tester.tap(
      find.byKey(_k('admin-removed-restore-late-night-pages')),
    );
    await tester.pumpAndSettle();
    expect(ModerationStore.instance.isListRemoved('late-night-pages'), isFalse);
    expect(find.byKey(_k('admin-removed-empty')), findsOneWidget);

    await _adminTop(tester);
    await tester.tap(find.byKey(_k('admin-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(_k('feed-allAges')), findsOneWidget);
    final Finder restoredCard = find.byKey(
      _k('share-card-allAges-late-night-pages'),
    );
    if (restoredCard.evaluate().isEmpty) {
      final ScrollableState feedState = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byKey(_k('feed-allAges')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      feedState.position.jumpTo(300);
      await tester.pumpAndSettle();
    }
    expect(restoredCard, findsOneWidget, reason: '恢复后清单应回到广场 feed');
    expect(ModerationStore.instance.isListPubliclyVisible(removedList), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('封禁用户：备注 → 用户页红色提示 → 解除封禁', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    await _openAdmin(tester);

    await _adminReveal(tester, find.byKey(_k('admin-report-action-report-2')));
    await tester.tap(find.byKey(_k('admin-report-action-report-2')));
    await tester.pumpAndSettle();
    await _confirmNote(tester, '疑似搬运他人书单，暂时封禁');

    final ShareList bannedList = SharePlazaMock.byId('city-corners')!;
    expect(
      ModerationStore.instance.bannedUserFor(bannedList.author)?.note,
      '疑似搬运他人书单，暂时封禁',
    );
    expect(ModerationStore.instance.pendingReportCount, 2);

    await _adminTop(tester);
    await tester.tap(find.byKey(_k('admin-tab-banned')));
    await tester.pumpAndSettle();
    await _adminReveal(
      tester,
      find.byKey(_k('admin-banned-10026388')),
    );
    expect(
      find.text('管理员备注：疑似搬运他人书单，暂时封禁'),
      findsOneWidget,
    );

    await tester.tap(find.byKey(_k('admin-banned-view-10026388')));
    await tester.pumpAndSettle();
    expect(find.byKey(_k('user-profile-page')), findsOneWidget);
    expect(find.byKey(_userBannedKey), findsOneWidget);
    expect(find.text('该用户已被封禁'), findsOneWidget);
    expect(
      find.text('管理员备注：疑似搬运他人书单，暂时封禁'),
      findsOneWidget,
    );
    expect(find.text('该用户发布的清单暂不可浏览。'), findsOneWidget);
    expect(find.byKey(_k('user-profile-list-count')), findsNothing);
    expect(
      SharePlazaMock.visibleOn(ShareShelf.allAges)
          .where(ModerationStore.instance.isListPubliclyVisible)
          .any((ShareList list) => list.id == 'city-corners'),
      isFalse,
    );

    await tester.tap(find.byKey(_k('user-profile-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(_adminPageKey), findsOneWidget);
    await _adminReveal(
      tester,
      find.byKey(_k('admin-banned-unban-10026388')),
    );
    await tester.tap(find.byKey(_k('admin-banned-unban-10026388')));
    await tester.pumpAndSettle();
    expect(ModerationStore.instance.bannedUsers, isEmpty);
    expect(find.byKey(_k('admin-banned-empty')), findsOneWidget);
    expect(ModerationStore.instance.isUserBanned(bannedList.author), isFalse);
    expect(
      SharePlazaMock.visibleOn(ShareShelf.allAges)
          .where(ModerationStore.instance.isListPubliclyVisible)
          .map((ShareList list) => list.id),
      contains('city-corners'),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('忽略举报：待处理数减少，不产生下架记录', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    await _openAdmin(tester);

    await _adminReveal(tester, find.byKey(_k('admin-report-ignore-report-1')));
    await tester.tap(find.byKey(_k('admin-report-ignore-report-1')));
    await tester.pumpAndSettle();

    expect(find.byKey(_k('admin-note-dialog')), findsNothing);
    expect(ModerationStore.instance.pendingReportCount, 2);
    expect(find.byKey(_k('admin-report-report-1')), findsNothing);
    expect(ModerationStore.instance.removedLists, isEmpty);
    expect(ModerationStore.instance.bannedUsers, isEmpty);

    await _adminTop(tester);
    await tester.tap(find.byKey(_k('admin-tab-removed')));
    await tester.pumpAndSettle();
    expect(find.byKey(_k('admin-removed-empty')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('广场设置：R18 开关、标签行数 3 / 不限联动详情', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);

    // 1）关闭 R18 → 回到广场只剩全年龄段（R18 段不构建）；再开启恢复。
    await _openSettings(tester);
    expect(
      tester.widget<Switch>(find.byKey(_k('settings-r18-switch'))).value,
      isTrue,
    );
    await tester.tap(find.byKey(_k('settings-r18-switch')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<Switch>(find.byKey(_k('settings-r18-switch'))).value,
      isFalse,
    );
    await tester.tap(find.byKey(_k('plaza-settings-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(_k('plaza-shelf-r18')), findsNothing);
    expect(find.byKey(_k('plaza-shelf-all-ages')), findsOneWidget);

    await _openSettings(tester);
    await tester.tap(find.byKey(_k('settings-r18-switch')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_k('plaza-settings-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(_k('plaza-shelf-r18')), findsOneWidget);

    // 2）作品标签行数改 3 → 详情卡片的 workTagRows == 3。
    await _openSettings(tester);
    await tester.tap(find.byKey(_k('settings-tag-rows-3')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_k('plaza-settings-back')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_k('share-card-allAges-rainy-rereads')));
    await tester.pumpAndSettle();
    await _scrollDetailToFirstItem(tester);
    expect(
      tester
          .widget<ShareItemTile>(find.byType(ShareItemTile).first)
          .workTagRows,
      3,
    );
    await tester.tap(find.byTooltip('返回广场'));
    await tester.pumpAndSettle();

    // 3）标签行数改「不限」→ 详情卡片 workTagRows == 0（不限制行数）。
    await _openSettings(tester);
    await tester.tap(find.byKey(_k('settings-tag-rows-unlimited')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_k('plaza-settings-back')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(_k('share-card-allAges-rainy-rereads')));
    await tester.pumpAndSettle();
    await _scrollDetailToFirstItem(tester);
    expect(
      tester
          .widget<ShareItemTile>(find.byType(ShareItemTile).first)
          .workTagRows,
      0,
    );
    expect(tester.takeException(), isNull);
  });
}
