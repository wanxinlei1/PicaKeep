// 广场通知：store 未读/已读、通知页、侧栏第二处入口与角标。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'mock_data.dart';
import 'models.dart';
import 'moderation_store.dart';
import 'notification_store.dart';
import 'pages/notifications_page.dart';
import 'preview.dart';

Finder _k(String value) => find.byKey(ValueKey<String>(value));

String _textOf(WidgetTester tester, String key) {
  final Finder finder = _k(key);
  expect(finder, findsOneWidget, reason: '应存在 $key');
  final Widget widget = tester.widget(finder);
  if (widget is Text) return widget.data ?? widget.textSpan!.toPlainText();
  fail('$key 不是 Text（实际 ${widget.runtimeType}）');
}

Future<void> _pumpApp(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(const SharePlazaPreviewApp());
  await tester.pumpAndSettle();
}

Future<void> _openDrawer(WidgetTester tester) async {
  await tester.tap(
    find.byKey(const ValueKey<String>('plaza-title')),
    warnIfMissed: false,
  );
  await tester.pumpAndSettle();
  expect(_k('plaza-drawer'), findsOneWidget);
}

Future<void> _openNotifications(WidgetTester tester) async {
  await _openDrawer(tester);
  final Finder entry = _k('plaza-drawer-notifications');
  expect(entry, findsOneWidget);
  await tester.ensureVisible(entry);
  await tester.pumpAndSettle();
  await tester.tap(entry);
  await tester.pumpAndSettle();
  expect(find.byType(NotificationsPage), findsOneWidget);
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

  test('通知 store：种子 2 条未读；单条已读 / 全部已读 / 新增置顶', () {
    final PlazaNotificationStore store = PlazaNotificationStore.instance;
    expect(store.items.length, 3);
    expect(store.unreadCount, 2);

    store.markRead('notice-seed-public-edit');
    expect(store.unreadCount, 1);
    expect(
      store.items
          .firstWhere(
              (PlazaNotification n) => n.id == 'notice-seed-public-edit')
          .read,
      isTrue,
    );

    store.add(
      kind: PlazaNotificationKind.moderation,
      title: '测试通知',
      body: '测试内容',
      listId: 'rainy-rereads',
    );
    expect(store.items.first.title, '测试通知');
    expect(store.unreadCount, 2);
    expect(store.items.first.read, isFalse);

    store.markAllRead();
    expect(store.unreadCount, 0);
    expect(store.items.every((PlazaNotification n) => n.read), isTrue);

    store.reset();
    expect(store.unreadCount, 2);
    expect(store.items.length, 3);
  });

  test('整改 / 举报动作会生成未读通知', () {
    final PlazaNotificationStore notifications =
        PlazaNotificationStore.instance;
    final ShareList rainy = SharePlazaMock.byId('rainy-rereads')!;
    final int before = notifications.unreadCount;

    ModerationStore.instance.applyRectification(
      rainy,
      action: ListRectificationAction.requestFix,
      reason: '请核对标签',
      pinned: false,
      recommended: false,
    );
    expect(notifications.unreadCount, before + 1);
    expect(notifications.items.first.title, '《雨天适合重读的六本旧书》收到整改通知');
    expect(notifications.items.first.body, '请核对标签');

    ModerationStore.instance.addListReport(
      list: rainy,
      reason: '内容不符',
      reporterName: '测试用户',
    );
    expect(notifications.unreadCount, before + 2);
    expect(notifications.items.first.title, '收到新举报：雨天适合重读的六本旧书');
    expect(notifications.items.first.body, '测试用户：内容不符');
  });

  testWidgets('侧栏第二处通知入口：角标 → 通知页 → 单条已读 → 全部已读', (
    WidgetTester tester,
  ) async {
    final PlazaNotificationStore store = PlazaNotificationStore.instance;
    await _pumpApp(tester);
    await _openDrawer(tester);

    // 入口在“最近看过”与“广场说明”之间，带未读数量。
    expect(_k('plaza-drawer-notifications'), findsOneWidget);
    expect(
      find.descendant(
        of: _k('plaza-drawer-notifications'),
        matching: find.text('2 条未读 · 点开查看'),
      ),
      findsOneWidget,
    );
    expect(_k('plaza-drawer-notifications-badge'), findsOneWidget);
    expect(
      find.descendant(
        of: _k('plaza-drawer-notifications-badge'),
        matching: find.text('2'),
      ),
      findsOneWidget,
    );

    await _openNotifications(tester);
    expect(_textOf(tester, 'notifications-summary'), '2 条未读 · 点一条标为已读');
    expect(
      _k('notification-unread-notice-seed-public-edit'),
      findsOneWidget,
    );
    expect(_k('notification-unread-notice-seed-approval'), findsOneWidget);
    expect(_k('notification-unread-notice-seed-system'), findsNothing);
    expect(_k('notifications-mark-all-read'), findsOneWidget);

    // 点一条 → 已读（未读点消失，摘要 -1）。
    await tester.tap(_k('notification-item-notice-seed-public-edit'));
    await tester.pumpAndSettle();
    expect(store.unreadCount, 1);
    expect(
      _textOf(tester, 'notifications-summary'),
      '1 条未读 · 点一条标为已读',
    );
    expect(
      _k('notification-unread-notice-seed-public-edit'),
      findsNothing,
    );

    // 返回侧栏：角标和文案同步为 1。
    await tester.tap(_k('notifications-back'));
    await tester.pumpAndSettle();
    expect(find.byType(NotificationsPage), findsNothing);
    await _openDrawer(tester);
    expect(
      find.descendant(
        of: _k('plaza-drawer-notifications'),
        matching: find.text('1 条未读 · 点开查看'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _k('plaza-drawer-notifications-badge'),
        matching: find.text('1'),
      ),
      findsOneWidget,
    );

    // 再进通知页 → 全部已读。
    await tester.tap(_k('plaza-drawer-notifications'));
    await tester.pumpAndSettle();
    await tester.tap(_k('notifications-mark-all-read'));
    await tester.pumpAndSettle();
    expect(store.unreadCount, 0);
    expect(_textOf(tester, 'notifications-summary'), '全部已读');
    expect(_k('notifications-mark-all-read'), findsOneWidget);

    // 返回侧栏：未读角标消失，显示“暂无未读通知”。
    await tester.tap(_k('notifications-back'));
    await tester.pumpAndSettle();
    await _openDrawer(tester);
    expect(
      find.descendant(
        of: _k('plaza-drawer-notifications'),
        matching: find.text('暂无未读通知'),
      ),
      findsOneWidget,
    );
    expect(_k('plaza-drawer-notifications-badge'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
