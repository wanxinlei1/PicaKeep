/// 管理员页（设计稿 mock）：举报、已下架清单、被封禁用户。
///
/// 只对管理员开放：侧栏只给管理员显示「管理」入口；页面自身也做一道入口
/// 守卫（真实实现必须由 Worker 校验管理员角色，不能只依赖前端隐藏）。
///
/// 下架 / 封禁时通过备注弹层填写说明（可留空）；备注会出现在清单详情页 /
/// 用户页的红色提示里。恢复 / 解除封禁后公开页恢复正常。所有状态都在会话内
/// 的 [ModerationStore] 中，重置演示数据后回到种子举报。
library;

import 'package:flutter/material.dart';

import '../mock_data.dart';
import '../moderation_store.dart';
import '../models.dart';
import '../routes.dart';
import '../tokens.dart';
import '../widgets/plaza_segmented_tabs.dart';
import '../widgets/user_identity.dart';
import 'user_profile_page.dart';

Route<void> buildAdminPageRoute() => MaterialPageRoute<void>(
      builder: (BuildContext context) => const AdminPage(),
    );

enum _AdminTab { reports, removed, banned }

class AdminPage extends StatefulWidget {
  const AdminPage({super.key});

  @override
  State<AdminPage> createState() => _AdminPageState();
}

class _AdminPageState extends State<AdminPage> {
  _AdminTab _tab = _AdminTab.reports;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    if (!SharePlazaMock.currentUser.isAdmin) {
      return Scaffold(
        key: const ValueKey<String>('admin-denied'),
        backgroundColor: cs.surface,
        body: SafeArea(
          child: Column(
            children: <Widget>[
              Align(
                alignment: Alignment.centerLeft,
                child: IconButton(
                  tooltip: '返回',
                  onPressed: () => Navigator.of(context).maybePop(),
                  icon: Icon(Icons.arrow_back_rounded, color: cs.onSurface),
                ),
              ),
              Expanded(
                child: Center(
                  child: Text(
                    '仅管理员可以访问管理页。',
                    style: PlazaType.body(context, color: cs.onSurfaceVariant),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Scaffold(
      key: const ValueKey<String>('admin-page'),
      backgroundColor: cs.surface,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
            child: Column(
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 10, 0),
                  child: SizedBox(
                    height: 48,
                    child: Row(
                      children: <Widget>[
                        IconButton(
                          key: const ValueKey<String>('admin-back'),
                          tooltip: '返回',
                          onPressed: () => Navigator.of(context).maybePop(),
                          icon: Icon(
                            Icons.arrow_back_rounded,
                            color: cs.onSurface,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            '管理',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: PlazaType.pageTitle(context),
                          ),
                        ),
                        const PlazaAdminBadge(
                          key: ValueKey<String>('admin-header-badge'),
                        ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: AnimatedBuilder(
                    animation: ModerationStore.instance,
                    builder: (BuildContext context, Widget? child) {
                      final ModerationStore store = ModerationStore.instance;
                      final List<ModerationReport> reports =
                          store.pendingReports;
                      final List<RemovedListInfo> removed = store.removedLists;
                      final List<BannedUserInfo> banned = store.bannedUsers;
                      return ListView(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                        children: <Widget>[
                          _AdminIntro(),
                          const SizedBox(height: 12),
                          PlazaSegmentedTabs<_AdminTab>(
                            segments: <PlazaSegment<_AdminTab>>[
                              PlazaSegment<_AdminTab>(
                                value: _AdminTab.reports,
                                label: '举报 ${reports.length}',
                                key: const ValueKey<String>(
                                  'admin-tab-reports',
                                ),
                              ),
                              PlazaSegment<_AdminTab>(
                                value: _AdminTab.removed,
                                label: '已下架 ${removed.length}',
                                key: const ValueKey<String>(
                                  'admin-tab-removed',
                                ),
                              ),
                              PlazaSegment<_AdminTab>(
                                value: _AdminTab.banned,
                                label: '被封禁 ${banned.length}',
                                key: const ValueKey<String>(
                                  'admin-tab-banned',
                                ),
                              ),
                            ],
                            selected: _tab,
                            onChanged: (_AdminTab next) =>
                                setState(() => _tab = next),
                            semanticGroupLabel: '管理分类',
                          ),
                          const SizedBox(height: 14),
                          if (_tab == _AdminTab.reports) ...<Widget>[
                            if (reports.isEmpty)
                              const _AdminEmpty(
                                key: ValueKey<String>('admin-reports-empty'),
                                icon: Icons.inbox_outlined,
                                text: '暂时没有待处理的举报。',
                              )
                            else
                              for (final ModerationReport report in reports)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 10),
                                  child: _ReportCard(
                                    key: ValueKey<String>(
                                      'admin-report-${report.id}',
                                    ),
                                    report: report,
                                    list: report.listId == null
                                        ? null
                                        : SharePlazaMock.byId(report.listId!),
                                    user: report.userGithubId == null
                                        ? null
                                        : _authorByGithubId(
                                            report.userGithubId!,
                                          ),
                                    onView: () => _viewReportTarget(report),
                                    onIgnore: () => _ignoreReport(report),
                                    onAction: () => _runReportAction(report),
                                  ),
                                ),
                          ],
                          if (_tab == _AdminTab.removed) ...<Widget>[
                            if (removed.isEmpty)
                              const _AdminEmpty(
                                key: ValueKey<String>('admin-removed-empty'),
                                icon: Icons.inventory_2_outlined,
                                text: '还没有下架过的清单。',
                              )
                            else
                              for (final RemovedListInfo info in removed)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 10),
                                  child: _RemovedCard(
                                    key: ValueKey<String>(
                                      'admin-removed-${info.listId}',
                                    ),
                                    info: info,
                                    list: SharePlazaMock.byId(info.listId),
                                    onView: () => _viewListById(info.listId),
                                    onRestore: () => _restoreList(info.listId),
                                  ),
                                ),
                          ],
                          if (_tab == _AdminTab.banned) ...<Widget>[
                            if (banned.isEmpty)
                              const _AdminEmpty(
                                key: ValueKey<String>('admin-banned-empty'),
                                icon: Icons.block_outlined,
                                text: '还没有被封禁的用户。',
                              )
                            else
                              for (final BannedUserInfo info in banned)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 10),
                                  child: _BannedCard(
                                    key: ValueKey<String>(
                                      'admin-banned-${info.githubId}',
                                    ),
                                    info: info,
                                    user: _authorByGithubId(info.githubId),
                                    onView: () => _viewUserByGithubId(
                                      info.githubId,
                                    ),
                                    onUnban: () => _unbanUser(info.githubId),
                                  ),
                                ),
                          ],
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ───────────────────────────── 数据解析 ─────────────────────────────

  ShareAuthor? _authorByGithubId(String githubId) {
    if (SharePlazaMock.currentUser.githubId == githubId) {
      return SharePlazaMock.currentUser;
    }
    for (final ShareList list in SharePlazaMock.lists) {
      if (list.author.githubId == githubId) return list.author;
    }
    return null;
  }

  ShareShelf _shelfForList(ShareList list) =>
      list.isVisibleOn(ShareShelf.allAges)
          ? ShareShelf.allAges
          : ShareShelf.r18;

  // ───────────────────────────── 导航 ─────────────────────────────

  void _viewListById(String listId) {
    final ShareList? list = SharePlazaMock.byId(listId);
    if (list == null) return;
    Navigator.of(context).push<void>(
      SharePlazaRoutes.listDetail(list: list, shelf: _shelfForList(list)),
    );
  }

  void _viewUserByGithubId(String githubId) {
    final ShareAuthor? user = _authorByGithubId(githubId);
    if (user == null) return;
    Navigator.of(context).push<void>(
      buildUserProfileRoute(user: user, shelf: ShareShelf.allAges),
    );
  }

  void _viewReportTarget(ModerationReport report) {
    if (report.targetType == ModerationTargetType.list) {
      _viewListById(report.listId ?? '');
    } else {
      _viewUserByGithubId(report.userGithubId ?? '');
    }
  }

  // ───────────────────────────── 处理动作 ─────────────────────────────

  void _showMessage(String message) {
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  void _ignoreReport(ModerationReport report) {
    ModerationStore.instance.dismissReport(report.id);
    _showMessage('已忽略这条举报');
  }

  Future<void> _runReportAction(ModerationReport report) async {
    if (report.targetType == ModerationTargetType.list) {
      final ShareList? list = SharePlazaMock.byId(report.listId ?? '');
      if (list == null) return;
      final String? note = await showDialog<String>(
        context: context,
        builder: (BuildContext dialogContext) => _ModerationNoteDialog(
          title: '下架清单',
          targetLabel: '《${list.title}》 · ${list.author.nickname}',
          actionLabel: '确认下架',
          hint: '会显示在清单详情的红色「已下架」提示里：如「该清单已被下架」+ 管理员备注。',
        ),
      );
      if (!mounted || note == null) return;
      ModerationStore.instance.removeList(list, note);
      _showMessage(
        note.isEmpty ? '已下架《${list.title}》' : '已下架《${list.title}》，管理员备注已记录',
      );
      return;
    }

    final ShareAuthor? user = _authorByGithubId(report.userGithubId ?? '');
    if (user == null) return;
    final String? note = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => _ModerationNoteDialog(
        title: '封禁用户',
        targetLabel: '${user.nickname} · GitHub ID · ${user.githubId}',
        actionLabel: '确认封禁',
        hint: '会显示在用户页的红色「已封禁」提示里；其公开清单也会从广场隐藏。',
      ),
    );
    if (!mounted || note == null) return;
    ModerationStore.instance.banUser(user, note);
    _showMessage(
      note.isEmpty
          ? '已封禁用户「${user.nickname}」'
          : '已封禁用户「${user.nickname}」，管理员备注已记录',
    );
  }

  void _restoreList(String listId) {
    ModerationStore.instance.restoreList(listId);
    _showMessage('已恢复该清单的公开浏览');
  }

  void _unbanUser(String githubId) {
    ModerationStore.instance.unbanUser(githubId);
    _showMessage('已解除该用户的封禁');
  }
}

// ───────────────────────────── 管理页部件 ─────────────────────────────

class _AdminIntro extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey<String>('admin-intro'),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '管理员模式',
            style: PlazaType.itemTitle(context).copyWith(
              fontSize: 14.5,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '处理举报、下架清单、封禁用户。下架或封禁时可写管理员备注，公开页会以红色提示显示。',
            style: PlazaType.bodySmall(
              context,
              color: cs.onSurfaceVariant,
            ).copyWith(fontSize: 12.5, height: 1.55),
          ),
        ],
      ),
    );
  }
}

class _AdminEmpty extends StatelessWidget {
  const _AdminEmpty({
    super.key,
    required this.icon,
    required this.text,
  });

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(20, 28, 20, 28),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.card),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        children: <Widget>[
          Icon(icon, size: 28, color: cs.onSurfaceVariant),
          const SizedBox(height: 10),
          Text(
            text,
            textAlign: TextAlign.center,
            style: PlazaType.body(context, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

class _ReportCard extends StatelessWidget {
  const _ReportCard({
    super.key,
    required this.report,
    required this.list,
    required this.user,
    required this.onView,
    required this.onIgnore,
    required this.onAction,
  });

  final ModerationReport report;
  final ShareList? list;
  final ShareAuthor? user;
  final VoidCallback onView;
  final VoidCallback onIgnore;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool isList = report.targetType == ModerationTargetType.list;
    final String title =
        isList ? (list?.title ?? '未知清单') : (user?.nickname ?? '未知用户');
    final String subtitle = isList
        ? (list == null
            ? '清单已不可用'
            : '作者 ${list!.author.nickname} · GitHub ID · ${list!.author.githubId}')
        : 'GitHub ID · ${report.userGithubId ?? ''}';
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.card),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: cs.secondaryContainer,
                  borderRadius: BorderRadius.circular(PlazaRadius.pill),
                ),
                child: Text(
                  isList ? '举报清单' : '举报用户',
                  style: PlazaType.badge(
                    context,
                    color: cs.onSecondaryContainer,
                  ).copyWith(fontSize: 10.5),
                ),
              ),
              const Spacer(),
              Text(
                report.timeLabel,
                style: PlazaType.meta(context).copyWith(fontSize: 11.5),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: PlazaType.itemTitle(context).copyWith(
              fontSize: 15,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: PlazaType.meta(context).copyWith(fontSize: 11.5),
          ),
          const SizedBox(height: 9),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(10),
              border:
                  Border.all(color: cs.outlineVariant.withValues(alpha: 0.7)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '举报理由',
                  style: PlazaType.meta(
                    context,
                    fontWeight: FontWeight.w600,
                  ).copyWith(fontSize: 11),
                ),
                const SizedBox(height: 3),
                Text(
                  report.reason,
                  style: PlazaType.bodySmall(
                    context,
                    color: cs.onSurface,
                  ).copyWith(fontSize: 12.5, height: 1.55),
                ),
                const SizedBox(height: 4),
                Text(
                  '举报人：${report.reporterName}',
                  style: PlazaType.meta(context).copyWith(fontSize: 11),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              OutlinedButton(
                key: ValueKey<String>('admin-report-view-${report.id}'),
                onPressed: onView,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                child: Text(isList ? '查看清单' : '查看用户页'),
              ),
              TextButton(
                key: ValueKey<String>('admin-report-ignore-${report.id}'),
                onPressed: onIgnore,
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                ),
                child: const Text('忽略'),
              ),
              FilledButton(
                key: ValueKey<String>('admin-report-action-${report.id}'),
                onPressed: onAction,
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  backgroundColor: cs.errorContainer,
                  foregroundColor: cs.onErrorContainer,
                ),
                child: Text(isList ? '下架清单' : '封禁用户'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _RemovedCard extends StatelessWidget {
  const _RemovedCard({
    super.key,
    required this.info,
    required this.list,
    required this.onView,
    required this.onRestore,
  });

  final RemovedListInfo info;
  final ShareList? list;
  final VoidCallback onView;
  final VoidCallback onRestore;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String title = list?.title ?? info.listId;
    final String author = list == null
        ? '作者信息不可用'
        : '${list!.author.nickname} · GitHub ID · ${list!.author.githubId}';
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.card),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: cs.errorContainer,
                  borderRadius: BorderRadius.circular(PlazaRadius.pill),
                ),
                child: Text(
                  '已下架',
                  style: PlazaType.badge(
                    context,
                    color: cs.onErrorContainer,
                  ).copyWith(fontSize: 10.5),
                ),
              ),
              const Spacer(),
              Text(
                info.removedAtLabel,
                style: PlazaType.meta(context).copyWith(fontSize: 11.5),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: PlazaType.itemTitle(context).copyWith(
              fontSize: 15,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            author,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: PlazaType.meta(context).copyWith(fontSize: 11.5),
          ),
          const SizedBox(height: 8),
          _AdminNoteBlock(
            note: info.note,
            operatorName: info.operatorName,
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            alignment: WrapAlignment.end,
            children: <Widget>[
              OutlinedButton(
                key: ValueKey<String>('admin-removed-view-${info.listId}'),
                onPressed: onView,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                child: const Text('查看清单'),
              ),
              FilledButton.tonal(
                key: ValueKey<String>('admin-removed-restore-${info.listId}'),
                onPressed: onRestore,
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                child: const Text('恢复展示'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _BannedCard extends StatelessWidget {
  const _BannedCard({
    super.key,
    required this.info,
    required this.user,
    required this.onView,
    required this.onUnban,
  });

  final BannedUserInfo info;
  final ShareAuthor? user;
  final VoidCallback onView;
  final VoidCallback onUnban;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String nickname = user?.nickname ?? '未知用户';
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.card),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              if (user != null)
                PlazaUserAvatar(author: user!, size: 36)
              else
                Icon(Icons.person_outline_rounded, color: cs.onSurfaceVariant),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      nickname,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: PlazaType.itemTitle(context).copyWith(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'GitHub ID · ${info.githubId}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: PlazaType.meta(context).copyWith(fontSize: 11.5),
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: cs.errorContainer,
                  borderRadius: BorderRadius.circular(PlazaRadius.pill),
                ),
                child: Text(
                  '已封禁',
                  style: PlazaType.badge(
                    context,
                    color: cs.onErrorContainer,
                  ).copyWith(fontSize: 10.5),
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          _AdminNoteBlock(
            note: info.note,
            operatorName: info.operatorName,
          ),
          const SizedBox(height: 4),
          Text(
            '${info.bannedAtLabel} · 操作人 ${info.operatorName}',
            style: PlazaType.meta(context).copyWith(fontSize: 11),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            alignment: WrapAlignment.end,
            children: <Widget>[
              OutlinedButton(
                key: ValueKey<String>('admin-banned-view-${info.githubId}'),
                onPressed: onView,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                child: const Text('查看用户页'),
              ),
              FilledButton.tonal(
                key: ValueKey<String>('admin-banned-unban-${info.githubId}'),
                onPressed: onUnban,
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                child: const Text('解除封禁'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AdminNoteBlock extends StatelessWidget {
  const _AdminNoteBlock({required this.note, required this.operatorName});

  final String note;
  final String operatorName;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String trimmed = note.trim();
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.7)),
      ),
      child: Text(
        trimmed.isEmpty ? '管理员备注：未填写' : '管理员备注：$trimmed',
        style: PlazaType.bodySmall(
          context,
          color: trimmed.isEmpty ? cs.onSurfaceVariant : cs.onSurface,
        ).copyWith(fontSize: 12.5, height: 1.55),
      ),
    );
  }
}

class _ModerationNoteDialog extends StatefulWidget {
  const _ModerationNoteDialog({
    required this.title,
    required this.targetLabel,
    required this.actionLabel,
    required this.hint,
  });

  final String title;
  final String targetLabel;
  final String actionLabel;
  final String hint;

  @override
  State<_ModerationNoteDialog> createState() => _ModerationNoteDialogState();
}

class _ModerationNoteDialogState extends State<_ModerationNoteDialog> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return AlertDialog(
      key: const ValueKey<String>('admin-note-dialog'),
      title: Text(widget.title),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              widget.targetLabel,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: PlazaType.itemTitle(context).copyWith(fontSize: 14),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey<String>('admin-note-field'),
              controller: _controller,
              autofocus: true,
              minLines: 2,
              maxLines: 3,
              maxLength: 200,
              textInputAction: TextInputAction.newline,
              decoration: InputDecoration(
                hintText: '写一条备注（可留空）',
                helperText: widget.hint,
                helperMaxLines: 3,
                helperStyle: PlazaType.meta(context).copyWith(fontSize: 11),
                counterStyle: PlazaType.meta(context).copyWith(fontSize: 10.5),
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const ValueKey<String>('admin-note-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey<String>('admin-note-confirm'),
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
          style: FilledButton.styleFrom(
            backgroundColor: cs.errorContainer,
            foregroundColor: cs.onErrorContainer,
            minimumSize: const Size(0, 48),
          ),
          child: Text(widget.actionLabel),
        ),
      ],
    );
  }
}
