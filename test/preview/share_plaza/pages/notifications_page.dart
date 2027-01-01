/// 广场通知页：从侧栏「通知」入口进入。
///
/// 预览数据在 [PlazaNotificationStore]；点一条标为已读，右上角可全部已读。
/// 正式由后端按用户下发并维护已读；通知里的清单 / 审批入口后续再接。
library;

import 'package:flutter/material.dart';

import '../notification_store.dart';
import '../tokens.dart';

class NotificationsPage extends StatelessWidget {
  const NotificationsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final PlazaNotificationStore store = PlazaNotificationStore.instance;
    return Scaffold(
      key: const ValueKey<String>('notifications-page'),
      backgroundColor: cs.surface,
      body: SafeArea(
        bottom: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: AnimatedBuilder(
              animation: store,
              builder: (BuildContext context, Widget? _) {
                final List<PlazaNotification> items = store.items;
                final int unread = store.unreadCount;
                return Column(
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: SizedBox(
                        height: 48,
                        child: Row(
                          children: <Widget>[
                            IconButton(
                              key: const ValueKey<String>(
                                'notifications-back',
                              ),
                              onPressed: () => Navigator.of(context).maybePop(),
                              tooltip: '返回',
                              icon: Icon(
                                Icons.arrow_back_rounded,
                                color: cs.onSurface,
                              ),
                            ),
                            const SizedBox(width: 2),
                            Expanded(
                              child: Text(
                                '通知',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: PlazaType.pageTitle(context)
                                    .copyWith(fontSize: 18),
                              ),
                            ),
                            TextButton(
                              key: const ValueKey<String>(
                                'notifications-mark-all-read',
                              ),
                              onPressed: unread > 0 ? store.markAllRead : null,
                              style: TextButton.styleFrom(
                                minimumSize: const Size(48, 40),
                                foregroundColor: cs.primary,
                                disabledForegroundColor:
                                    cs.onSurfaceVariant.withValues(alpha: 0.5),
                                textStyle: PlazaType.action(
                                  context,
                                  color: cs.primary,
                                ),
                              ),
                              child: const Text('全部已读'),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (items.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
                        child: Row(
                          children: <Widget>[
                            Text(
                              unread > 0 ? '$unread 条未读 · 点一条标为已读' : '全部已读',
                              key: const ValueKey<String>(
                                'notifications-summary',
                              ),
                              style: PlazaType.meta(context)
                                  .copyWith(fontSize: 12),
                            ),
                          ],
                        ),
                      ),
                    Expanded(
                      child: items.isEmpty
                          ? const _EmptyNotifications()
                          : ListView.builder(
                              key: const ValueKey<String>(
                                'notifications-list',
                              ),
                              padding: const EdgeInsets.fromLTRB(
                                16,
                                2,
                                16,
                                28,
                              ),
                              itemCount: items.length,
                              itemBuilder: (BuildContext context, int index) {
                                final PlazaNotification item = items[index];
                                return Padding(
                                  padding: const EdgeInsets.only(bottom: 10),
                                  child: _NotificationCard(item: item),
                                );
                              },
                            ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _NotificationCard extends StatelessWidget {
  const _NotificationCard({required this.item});

  final PlazaNotification item;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final (Color tint, Color onTint, IconData icon) = switch (item.kind) {
      PlazaNotificationKind.listUpdate => (
          cs.secondaryContainer,
          cs.onSecondaryContainer,
          Icons.edit_note_rounded,
        ),
      PlazaNotificationKind.approval => (
          cs.tertiaryContainer,
          cs.onTertiaryContainer,
          Icons.fact_check_outlined,
        ),
      PlazaNotificationKind.moderation => (
          cs.errorContainer,
          cs.onErrorContainer,
          Icons.gavel_rounded,
        ),
      PlazaNotificationKind.system => (
          cs.primaryContainer,
          cs.onPrimaryContainer,
          Icons.info_outline_rounded,
        ),
    };
    final bool unread = !item.read;
    return Material(
      color: unread ? cs.surfaceContainer : cs.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: unread
              ? cs.primary.withValues(alpha: 0.22)
              : cs.outlineVariant.withValues(alpha: 0.7),
          width: 0.7,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey<String>('notification-item-${item.id}'),
        onTap: unread
            ? () => PlazaNotificationStore.instance.markRead(item.id)
            : null,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: tint,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, size: 18, color: onTint),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        if (unread) ...<Widget>[
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Container(
                              key: ValueKey<String>(
                                'notification-unread-${item.id}',
                              ),
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: cs.primary,
                                shape: BoxShape.circle,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        Expanded(
                          child: Text(
                            item.title,
                            style: PlazaType.itemTitle(context).copyWith(
                              fontSize: 14,
                              fontWeight:
                                  unread ? FontWeight.w600 : FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      item.body,
                      style: PlazaType.bodySmall(
                        context,
                        color: cs.onSurfaceVariant,
                      ).copyWith(fontSize: 12.5, height: 1.45),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      item.timeLabel,
                      style: PlazaType.meta(context).copyWith(fontSize: 11),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyNotifications extends StatelessWidget {
  const _EmptyNotifications();

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Center(
      key: const ValueKey<String>('notifications-empty'),
      child: Padding(
        padding: const EdgeInsets.only(bottom: 60),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.notifications_none_rounded,
              size: 40,
              color: cs.onSurfaceVariant.withValues(alpha: 0.6),
            ),
            const SizedBox(height: 10),
            Text(
              '暂无通知',
              style: PlazaType.sectionTitle(context).copyWith(fontSize: 15),
            ),
            const SizedBox(height: 4),
            Text(
              '清单更新、审批与管理员处理会出现在这里。',
              textAlign: TextAlign.center,
              style: PlazaType.meta(context).copyWith(fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }
}
