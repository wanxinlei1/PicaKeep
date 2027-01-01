/// 分享清单广场 · 通知（设计稿 mock，会话内状态）。
///
/// 正式由后端按用户下发、维护已读；预览里用内存列表模拟“清单更新 / 待确认 /
/// 管理员处理 / 系统”几类通知，侧栏只显示未读数量，点进 [NotificationsPage]
/// 查看并标已读。
library;

import 'package:flutter/foundation.dart';

enum PlazaNotificationKind { listUpdate, approval, moderation, system }

@immutable
class PlazaNotification {
  const PlazaNotification({
    required this.id,
    required this.kind,
    required this.title,
    required this.body,
    required this.timeLabel,
    this.listId,
    this.read = false,
  });

  final String id;
  final PlazaNotificationKind kind;
  final String title;
  final String body;
  final String timeLabel;
  final String? listId;
  final bool read;

  PlazaNotification copyWith({bool? read}) => PlazaNotification(
        id: id,
        kind: kind,
        title: title,
        body: body,
        timeLabel: timeLabel,
        listId: listId,
        read: read ?? this.read,
      );
}

class PlazaNotificationStore extends ChangeNotifier {
  PlazaNotificationStore._() {
    _seed();
  }

  static final PlazaNotificationStore instance = PlazaNotificationStore._();

  final List<PlazaNotification> _items = <PlazaNotification>[];
  int _seq = 0;

  void _seed() {
    _items
      ..clear()
      ..addAll(const <PlazaNotification>[
        PlazaNotification(
          id: 'notice-seed-public-edit',
          kind: PlazaNotificationKind.listUpdate,
          title: '《雨天适合重读的六本旧书》有新改动',
          body: '公共清单的编辑会直接生效；有人调整了简介与标签。',
          timeLabel: '10 分钟前',
          listId: 'rainy-rereads',
        ),
        PlazaNotification(
          id: 'notice-seed-approval',
          kind: PlazaNotificationKind.approval,
          title: '《关于告别，我想推荐这些》有 1 条待确认的编辑',
          body: '有人提交了编辑；你确认后才会生效。',
          timeLabel: '2 小时前',
          listId: 'goodbye-letters',
        ),
        PlazaNotification(
          id: 'notice-seed-system',
          kind: PlazaNotificationKind.system,
          title: '广场说明',
          body: '清单只整理收藏，不托管漫画图片或文件本身。',
          timeLabel: '昨天',
          read: true,
        ),
      ]);
    _seq = 0;
  }

  List<PlazaNotification> get items =>
      List<PlazaNotification>.unmodifiable(_items);

  int get unreadCount =>
      _items.where((PlazaNotification item) => !item.read).length;

  void add({
    required PlazaNotificationKind kind,
    required String title,
    required String body,
    String? listId,
    String timeLabel = '刚刚',
  }) {
    _seq += 1;
    _items.insert(
      0,
      PlazaNotification(
        id: 'notice-local-$_seq',
        kind: kind,
        title: title,
        body: body,
        timeLabel: timeLabel,
        listId: listId,
      ),
    );
    notifyListeners();
  }

  void markRead(String id) {
    final int index = _items.indexWhere(
      (PlazaNotification item) => item.id == id,
    );
    if (index < 0 || _items[index].read) return;
    _items[index] = _items[index].copyWith(read: true);
    notifyListeners();
  }

  void markAllRead() {
    bool changed = false;
    for (int i = 0; i < _items.length; i++) {
      if (!_items[i].read) {
        _items[i] = _items[i].copyWith(read: true);
        changed = true;
      }
    }
    if (changed) notifyListeners();
  }

  void reset() {
    _seed();
    notifyListeners();
  }
}
