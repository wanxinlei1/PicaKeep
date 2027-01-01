/// 分享清单广场 · 管理状态的会话内存储（设计稿 mock）。
///
/// 真实实现应由 Cloudflare Worker + D1 承担：举报、下架记录、封禁记录与管理员
/// 备注都要落库并由服务端判权；这里只在内存里模拟，便于在预览里走通「处理举报
/// → 下架清单 / 封禁用户 → 填备注 → 公开页红色提示 → 恢复 / 解封」的闭环。
///
/// 不负责账号鉴权：谁能进入管理页、执行操作，由调用方按管理员身份控制；正式
/// 实现中所有接口都必须在服务端再次校验管理员角色。
library;

import 'package:flutter/foundation.dart';

import 'mock_data.dart';
import 'models.dart';
import 'notification_store.dart';

enum ModerationTargetType { list, user }

/// 管理员「整改」页可执行的处理。
enum ListRectificationAction { requestFix, hide, restore }

/// 一条管理员整改/处理记录（预览会话内）。
@immutable
class RectificationNotice {
  const RectificationNotice({
    required this.listId,
    required this.reason,
    required this.action,
    required this.timeLabel,
    required this.operatorName,
  });

  final String listId;
  final String reason;
  final ListRectificationAction action;
  final String timeLabel;
  final String operatorName;
}

/// 一条待处理/已处理的举报。
@immutable
class ModerationReport {
  const ModerationReport({
    required this.id,
    required this.targetType,
    this.listId,
    this.userGithubId,
    required this.reason,
    required this.reporterName,
    required this.timeLabel,
    this.handled = false,
  });

  final String id;
  final ModerationTargetType targetType;
  final String? listId;
  final String? userGithubId;
  final String reason;
  final String reporterName;
  final String timeLabel;
  final bool handled;

  ModerationReport copyWith({bool? handled}) => ModerationReport(
        id: id,
        targetType: targetType,
        listId: listId,
        userGithubId: userGithubId,
        reason: reason,
        reporterName: reporterName,
        timeLabel: timeLabel,
        handled: handled ?? this.handled,
      );
}

/// 一条已下架清单记录（含管理员备注）。
@immutable
class RemovedListInfo {
  const RemovedListInfo({
    required this.listId,
    required this.note,
    required this.removedAtLabel,
    required this.operatorName,
  });

  final String listId;
  final String note;
  final String removedAtLabel;
  final String operatorName;
}

/// 一条被封禁用户记录（含管理员备注）。
@immutable
class BannedUserInfo {
  const BannedUserInfo({
    required this.githubId,
    required this.note,
    required this.bannedAtLabel,
    required this.operatorName,
  });

  final String githubId;
  final String note;
  final String bannedAtLabel;
  final String operatorName;
}

class ModerationStore extends ChangeNotifier {
  ModerationStore._() {
    _seed();
  }

  static final ModerationStore instance = ModerationStore._();

  final List<ModerationReport> _reports = <ModerationReport>[];
  final Map<String, RemovedListInfo> _removedLists =
      <String, RemovedListInfo>{};
  final Map<String, BannedUserInfo> _bannedUsers = <String, BannedUserInfo>{};
  final Map<String, RectificationNotice> _rectificationNotices =
      <String, RectificationNotice>{};
  final Set<String> _pinnedLists = <String>{};
  final Set<String> _recommendedLists = <String>{};
  int _reportSeq = 0;

  void _seed() {
    _reports
      ..clear()
      ..addAll(const <ModerationReport>[
        ModerationReport(
          id: 'report-1',
          targetType: ModerationTargetType.list,
          listId: 'late-night-pages',
          reason: '有用户反映这份清单混入了不适合全年龄浏览的内容，希望复核一下。',
          reporterName: '半糖',
          timeLabel: '2 小时前',
        ),
        ModerationReport(
          id: 'report-2',
          targetType: ModerationTargetType.user,
          userGithubId: '10026388',
          reason: '疑似把别人的书单整理后当作自己的发布，署名与内容对不上。',
          reporterName: '纸灯',
          timeLabel: '昨天',
        ),
        ModerationReport(
          id: 'report-3',
          targetType: ModerationTargetType.list,
          listId: 'insomnia-eight',
          reason: '标题与封面在 R18 档也显得不太合适，请管理员确认。',
          reporterName: '夜航船',
          timeLabel: '3 天前',
        ),
      ]);
    _removedLists.clear();
    _bannedUsers.clear();
    _rectificationNotices.clear();
    _pinnedLists.clear();
    _recommendedLists.clear();
    _reportSeq = 0;
  }

  /// 清空本轮处理并回到种子举报（预览的「重置演示数据」会调用）。
  void reset() {
    _seed();
    notifyListeners();
  }

  List<ModerationReport> get pendingReports =>
      List<ModerationReport>.unmodifiable(
        _reports.where((ModerationReport report) => !report.handled),
      );

  int get pendingReportCount => _reports.where((r) => !r.handled).length;

  List<RemovedListInfo> get removedLists =>
      List<RemovedListInfo>.unmodifiable(_removedLists.values);

  List<BannedUserInfo> get bannedUsers =>
      List<BannedUserInfo>.unmodifiable(_bannedUsers.values);

  bool isListRemoved(String listId) => _removedLists.containsKey(listId);

  RemovedListInfo? removedListFor(String listId) => _removedLists[listId];

  bool isUserBanned(ShareAuthor user) =>
      user.githubId.isNotEmpty && _bannedUsers.containsKey(user.githubId);

  BannedUserInfo? bannedUserFor(ShareAuthor user) =>
      user.githubId.isEmpty ? null : _bannedUsers[user.githubId];

  bool isListPubliclyVisible(ShareList list) =>
      list.type != ShareListType.hidden &&
      !isListRemoved(list.id) &&
      !isUserBanned(list.author);

  /// 清单的第 4 状态「不显示」：复用下架记录；否则沿用清单原本的
  /// 1 全年龄 / 2 部分可见 / 3 R18 类型。
  ShareListType effectiveTypeFor(ShareList list) =>
      isListRemoved(list.id) ? ShareListType.hidden : list.type;

  // ── 管理员展示设置：置顶 / 推荐（仅管理员入口可改） ───────────────────

  bool isListPinned(String listId) => _pinnedLists.contains(listId);

  bool isListRecommended(String listId) => _recommendedLists.contains(listId);

  void setListPinned(String listId, bool pinned) {
    final bool changed =
        pinned ? _pinnedLists.add(listId) : _pinnedLists.remove(listId);
    if (changed) notifyListeners();
  }

  void setListRecommended(String listId, bool recommended) {
    final bool changed = recommended
        ? _recommendedLists.add(listId)
        : _recommendedLists.remove(listId);
    if (changed) notifyListeners();
  }

  // ── 整改 / 举报 ─────────────────────────────────────────────────────────

  /// 最近一次管理员对该清单的整改 / 处理记录（作者通知页尚未做，先留数据）。
  RectificationNotice? rectificationNoticeFor(String listId) =>
      _rectificationNotices[listId];

  /// 管理员在「整改」页提交：按 [action] 要求整改 / 设为不显示（复用下架状态）/
  /// 恢复显示，并保存置顶、推荐与必填理由。
  void applyRectification(
    ShareList list, {
    required ListRectificationAction action,
    required String reason,
    required bool pinned,
    required bool recommended,
  }) {
    final String trimmed = reason.trim();
    switch (action) {
      case ListRectificationAction.requestFix:
        break;
      case ListRectificationAction.hide:
        removeList(list, trimmed);
      case ListRectificationAction.restore:
        restoreList(list.id);
    }
    if (pinned) {
      _pinnedLists.add(list.id);
    } else {
      _pinnedLists.remove(list.id);
    }
    if (recommended) {
      _recommendedLists.add(list.id);
    } else {
      _recommendedLists.remove(list.id);
    }
    _rectificationNotices[list.id] = RectificationNotice(
      listId: list.id,
      reason: trimmed,
      action: action,
      timeLabel: '刚刚',
      operatorName: SharePlazaMock.currentUser.nickname,
    );
    PlazaNotificationStore.instance.add(
      kind: PlazaNotificationKind.moderation,
      title: switch (action) {
        ListRectificationAction.requestFix => '《${list.title}》收到整改通知',
        ListRectificationAction.hide => '《${list.title}》已设为不显示',
        ListRectificationAction.restore => '《${list.title}》已恢复显示',
      },
      body: trimmed,
      listId: list.id,
    );
    notifyListeners();
  }

  /// 用户提交举报（理由由举报页校验并传入）。
  ModerationReport addListReport({
    required ShareList list,
    required String reason,
    required String reporterName,
  }) {
    _reportSeq += 1;
    final ModerationReport report = ModerationReport(
      id: 'report-local-$_reportSeq',
      targetType: ModerationTargetType.list,
      listId: list.id,
      reason: reason.trim(),
      reporterName: reporterName,
      timeLabel: '刚刚',
    );
    _reports.add(report);
    PlazaNotificationStore.instance.add(
      kind: PlazaNotificationKind.moderation,
      title: '收到新举报：${list.title}',
      body: '$reporterName：${reason.trim()}',
      listId: list.id,
    );
    notifyListeners();
    return report;
  }

  /// 忽略一条举报：保留记录但不再出现在待处理里。
  void dismissReport(String reportId) {
    final int index =
        _reports.indexWhere((ModerationReport r) => r.id == reportId);
    if (index < 0 || _reports[index].handled) return;
    _reports[index] = _reports[index].copyWith(handled: true);
    notifyListeners();
  }

  /// 下架一份清单：记录管理员备注，并把指向这份清单的待处理举报标为已处理。
  void removeList(ShareList list, String note) {
    _removedLists[list.id] = RemovedListInfo(
      listId: list.id,
      note: note.trim(),
      removedAtLabel: '刚刚',
      operatorName: SharePlazaMock.currentUser.nickname,
    );
    _resolveReports((ModerationReport r) =>
        r.targetType == ModerationTargetType.list && r.listId == list.id);
    notifyListeners();
  }

  void restoreList(String listId) {
    if (_removedLists.remove(listId) != null) notifyListeners();
  }

  /// 封禁用户：记录管理员备注，并处理指向该用户的举报。
  void banUser(ShareAuthor user, String note) {
    if (user.githubId.isEmpty) return;
    _bannedUsers[user.githubId] = BannedUserInfo(
      githubId: user.githubId,
      note: note.trim(),
      bannedAtLabel: '刚刚',
      operatorName: SharePlazaMock.currentUser.nickname,
    );
    _resolveReports((ModerationReport r) =>
        r.targetType == ModerationTargetType.user &&
        r.userGithubId == user.githubId);
    notifyListeners();
  }

  void unbanUser(String githubId) {
    if (_bannedUsers.remove(githubId) != null) notifyListeners();
  }

  void _resolveReports(bool Function(ModerationReport) matches) {
    for (int i = 0; i < _reports.length; i++) {
      final ModerationReport report = _reports[i];
      if (!report.handled && matches(report)) {
        _reports[i] = report.copyWith(handled: true);
      }
    }
  }
}
