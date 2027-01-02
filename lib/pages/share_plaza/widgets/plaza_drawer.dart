/// 广场全高侧栏内容：保留全部真实入口，按设计稿圆角分组卡片排版。
library;

import 'package:flutter/material.dart';

import '../plaza_shared.dart';
import '../plaza_store.dart';
import '../tokens.dart';

class PlazaDrawerPanel extends StatelessWidget {
  const PlazaDrawerPanel({
    super.key,
    required this.user,
    required this.remaining,
    required this.unread,
    required this.pendingReports,
    required this.onClose,
    required this.onOpen,
    required this.onShowPublishNotes,
  });

  final PlazaJson? user;
  final int? remaining;
  final int unread;
  final int pendingReports;
  final VoidCallback onClose;
  final ValueChanged<String> onOpen;
  final VoidCallback onShowPublishNotes;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final currentUser = user;
    final isAdmin = currentUser?['isAdmin'] == true;
    final displayName = currentUser?['displayName']?.toString().trim();
    final login = currentUser?['login']?.toString().trim();
    final name = (displayName != null && displayName.isNotEmpty)
        ? displayName
        : (login != null && login.isNotEmpty ? login : '登录 GitHub');
    return Material(
      key: const ValueKey('plaza-drawer-panel'),
      color: cs.surfaceContainerLow,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: cs.outlineVariant, width: 0.7),
      ),
      child: SafeArea(
        top: true,
        bottom: true,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 8, 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '广场',
                      style: PlazaType.screenTitle(context),
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭侧栏',
                    onPressed: onClose,
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
                children: [
                  _AccountCard(
                    user: currentUser,
                    name: name,
                    isAdmin: isAdmin,
                    remaining: remaining,
                    onTap: () => onOpen('account'),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: _QuickActionButton(
                          icon: Icons.bookmarks_outlined,
                          label: '我的清单',
                          emphasized: false,
                          onTap: () => onOpen('mine'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _QuickActionButton(
                          icon: Icons.add_rounded,
                          label: '新建清单',
                          emphasized: true,
                          onTap: () => onOpen('new'),
                        ),
                      ),
                    ],
                  ),
                  if (isAdmin) ...[
                    const SizedBox(height: 12),
                    _DrawerListCard(
                      children: [
                        _DrawerRow(
                          icon: Icons.shield_outlined,
                          title: '管理与整改',
                          subtitle: '举报 · 下架 · 封禁',
                          badgeText: pendingReports > 0
                              ? '待处理 $pendingReports'
                              : null,
                          onTap: () => onOpen('admin'),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 12),
                  _DrawerListCard(
                    children: [
                      _DrawerRow(
                        icon: Icons.edit_note_rounded,
                        title: '本地草稿',
                        onTap: () => onOpen('drafts'),
                      ),
                      _DrawerRow(
                        icon: Icons.bookmark_outline_rounded,
                        title: '收藏的清单',
                        onTap: () => onOpen('saved'),
                      ),
                      _DrawerRow(
                        icon: Icons.history_rounded,
                        title: '最近看过',
                        onTap: () => onOpen('recent'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  _DrawerListCard(
                    children: [
                      _DrawerRow(
                        icon: Icons.notifications_none_rounded,
                        title: '通知',
                        subtitle: unread > 0 ? '$unread 条未读 · 点开查看' : '暂无未读通知',
                        badgeText: unread > 0 ? '$unread' : null,
                        onTap: () => onOpen('notifications'),
                      ),
                      _DrawerRow(
                        icon: Icons.people_outline_rounded,
                        title: '协作审批',
                        onTap: () => onOpen('proposals'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainer,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: cs.outlineVariant, width: 0.7),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.info_outline_rounded,
                                size: 17, color: cs.onSurfaceVariant),
                            const SizedBox(width: 6),
                            Text(
                              '广场说明',
                              style: PlazaType.itemTitle(context),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        for (final line in const [
                          '全年龄档只展示全年龄条目；混合清单会自动筛掉 R18 条目，R18 内容仅在开启 R18 开关后出现。',
                          '清单只整理收藏，不托管漫画图片或文件本身。',
                          '草稿保存在本机，发布前不会上传；确认发布后才会公开到广场。',
                        ])
                          Padding(
                            padding: const EdgeInsets.only(bottom: 5),
                            child: Text(
                              '• $line',
                              style: PlazaType.bodySmall(context)
                                  .copyWith(height: 1.48),
                            ),
                          ),
                        Align(
                          alignment: Alignment.centerRight,
                          child: TextButton.icon(
                            onPressed: onShowPublishNotes,
                            icon: const Icon(Icons.menu_book_outlined, size: 16),
                            label: const Text('发布须知'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AccountCard extends StatelessWidget {
  const _AccountCard({
    required this.user,
    required this.name,
    required this.isAdmin,
    required this.remaining,
    required this.onTap,
  });

  final PlazaJson? user;
  final String name;
  final bool isAdmin;
  final int? remaining;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final subtitle = user == null
        ? '登录后可发布与协作'
        : 'GitHub ID · ${user!['id']} · 今日还可提交 ${remaining ?? "—"} 份';
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 56),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          child: Row(
            children: [
              PlazaAvatar(url: user?['avatarUrl'] as String?, radius: 22),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: PlazaType.itemTitle(context)
                                .copyWith(fontSize: 15.5, fontWeight: FontWeight.w700),
                          ),
                        ),
                        if (isAdmin) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: cs.primaryContainer,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '管理员',
                              style: PlazaType.meta(
                                context,
                                color: cs.onPrimaryContainer,
                                fontWeight: FontWeight.w600,
                              ).copyWith(fontSize: 10.5),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: PlazaType.bodySmall(context).copyWith(fontSize: 11.5),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
            ],
          ),
        ),
      ),
    );
  }
}

class _QuickActionButton extends StatelessWidget {
  const _QuickActionButton({
    required this.icon,
    required this.label,
    required this.emphasized,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool emphasized;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bg = emphasized ? cs.primaryContainer : cs.surfaceContainerHigh;
    final fg = emphasized ? cs.onPrimaryContainer : cs.onSurface;
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: 48,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 18, color: fg),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: PlazaType.body(context).copyWith(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DrawerListCard extends StatelessWidget {
  const _DrawerListCard({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surfaceContainer,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: cs.outlineVariant, width: 0.7),
      ),
      child: Column(
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0)
              Divider(
                height: 0.7,
                thickness: 0.7,
                indent: 52,
                endIndent: 10,
                color: cs.outlineVariant.withValues(alpha: 0.7),
              ),
            children[i],
          ],
        ],
      ),
    );
  }
}

class _DrawerRow extends StatelessWidget {
  const _DrawerRow({
    required this.icon,
    required this.title,
    this.subtitle,
    this.badgeText,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final String? badgeText;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 50),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: [
              Icon(icon, size: 22, color: cs.onSurfaceVariant),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: PlazaType.body(context).copyWith(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurface,
                      ),
                    ),
                    if (subtitle != null && subtitle!.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: PlazaType.bodySmall(context)
                            .copyWith(fontSize: 11.5),
                      ),
                    ],
                  ],
                ),
              ),
              if (badgeText != null) ...[
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: cs.errorContainer,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    badgeText!,
                    style: PlazaType.meta(
                      context,
                      color: cs.onErrorContainer,
                      fontWeight: FontWeight.w700,
                    ).copyWith(fontSize: 11),
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Icon(Icons.chevron_right_rounded,
                  size: 18, color: cs.onSurfaceVariant),
            ],
          ),
        ),
      ),
    );
  }
}
