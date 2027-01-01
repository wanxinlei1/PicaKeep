/// 分享清单广场 · 侧栏「收藏与足迹」。
///
/// 参照 AI 会话侧栏：宽 min(312, 0.86×屏宽)，由广场页自绘跟手位移与遮罩，
/// 这里只负责内容。用户反馈「清单索引」与主广场列表重复，现改为：
/// 1. 我的收藏清单 —— 详情右上角书签的会话内共享状态，按当前档位过滤；
/// 2. 最近看过 —— 本次会话打开过的清单，最近在前、去重，按当前档位过滤；
/// 3. 广场说明短卡 + 「发布须知」入口（调用现有浮层）。
///
/// 头部保留「广场」标题与关闭按钮，其下是当前预览账号的信息块（圆形头像 +
/// 用户名 + GitHub ID）：整块可点 → 打开「我的页」；管理员额外显示「管理员」
/// 徽标（普通用户不显示）。本地预览用 mock 账号「晚风收件箱」，真实实现用
/// GitHub 的 avatar_url / login / id。原「我的
/// 广场 · 收藏与足迹」副标题与「全年龄 · 共 N 份」「R18 档已隐藏」chip 已
/// 移除：档位数量与 R18 隐藏提示只由广场主页面 meta 行承担，侧栏不再重复。
///
/// 全年龄档 / R18 关闭时，收藏与最近只保留当前档位可见的清单（调用方已用
/// [ShareList.isVisibleOn] 过滤），条目数一律用 [ShareList.visibleCount]，
/// 绝不出现 R18-only 清单或被隐藏条目的数量。快捷入口都接真实路由（我的
/// 清单 / 新建清单）；清单条目点开后由广场页先关侧栏再 push 详情。
///
/// 可点区一律 ≥48dp：关闭按钮 48×48、账号块 ≥56 高、快捷入口 48 高、
/// 收藏/最近行 ≥56 高、发布须知按钮 48 高。
library;

import 'package:flutter/material.dart';

import '../mock_data.dart';
import '../moderation_store.dart';
import '../models.dart';
import '../notification_store.dart';
import '../tokens.dart';
import 'user_identity.dart';

class PlazaDrawer extends StatelessWidget {
  const PlazaDrawer({
    super.key,
    required this.shelf,
    required this.r18Enabled,
    required this.count,
    required this.savedLists,
    required this.recentLists,
    required this.onClose,
    required this.onOpenMyLists,
    required this.onCreateList,
    required this.onOpenList,
    required this.onShowNotes,
    required this.onOpenAccount,
    required this.onOpenAdmin,
    required this.onOpenSavedLists,
    required this.onOpenRecentLists,
    required this.onOpenNotifications,
  });

  /// 当前真正生效的档位（R18 关闭时广场页已折算为全年龄），用于收藏 / 最近
  /// 行的可见条数与小封面取图。
  final ShareShelf shelf;

  /// 保留的调用方参数：R18 关闭提示现由主页面 meta 行展示，侧栏不再重复显示。
  final bool r18Enabled;

  /// 保留的调用方参数：当前档位清单数只由主页面 meta 行展示，侧栏不再重复
  /// 显示（加载中 / 失败时主页面也不显示数字）。
  final int? count;

  /// 当前档位可见的已收藏清单（调用方已按档位过滤，保持 feed 顺序）。
  final List<ShareList> savedLists;

  /// 当前档位可见的最近看过清单（调用方已按档位过滤，最近在前）。
  final List<ShareList> recentLists;

  final VoidCallback onClose;
  final VoidCallback onOpenMyLists;
  final VoidCallback onCreateList;
  final ValueChanged<ShareList> onOpenList;
  final VoidCallback onShowNotes;

  /// 点侧栏账号块（头像/用户名/GitHub ID 整块）→ 打开当前用户的「我的页」。
  final VoidCallback onOpenAccount;

  /// 管理员点击侧栏「管理」入口 → 打开管理页（仅管理员入口可见）。
  final VoidCallback onOpenAdmin;

  /// 侧栏两个入口：「我的收藏清单」/「最近看过」分别进入完整列表页。
  final VoidCallback onOpenSavedLists;
  final VoidCallback onOpenRecentLists;

  /// 侧栏「通知」入口 → 通知页。
  final VoidCallback onOpenNotifications;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;

    return Material(
      key: const ValueKey<String>('plaza-drawer'),
      color: cs.surfaceContainerLow,
      clipBehavior: Clip.antiAlias,
      // 满高侧栏不做右侧圆角：遮罩只从抽屉右缘开始盖，若留圆角缺口会露出
      // 未压暗的页面，形成上下两块白色残角；方角满高面板更干净。
      shape: RoundedRectangleBorder(
        side: BorderSide(color: cs.outlineVariant, width: 0.7),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // ── 头部：广场 + 关闭；其下为当前预览账号（头像 / 用户名 / ID）──
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 8, 0),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '广场',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: PlazaType.pageTitle(context).copyWith(
                        fontSize: 20,
                      ),
                    ),
                  ),
                  IconButton(
                    key: const ValueKey<String>('plaza-drawer-close'),
                    onPressed: onClose,
                    tooltip: '关闭侧栏',
                    icon: Icon(Icons.close_rounded, color: cs.onSurface),
                  ),
                ],
              ),
            ),

            // ── 账号块：整块可点 → 我的页；管理员才显示「管理员」徽标 ───
            _DrawerAccountBlock(
              user: SharePlazaMock.currentUser,
              onTap: onOpenAccount,
            ),

            // ── 快捷入口：都接真实路由，不放占位 ───────────────────────
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: _DrawerQuickEntry(
                      key: const ValueKey<String>('plaza-drawer-my-lists'),
                      icon: Icons.bookmarks_outlined,
                      label: '我的清单',
                      onTap: onOpenMyLists,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _DrawerQuickEntry(
                      key: const ValueKey<String>('plaza-drawer-create'),
                      icon: Icons.add_rounded,
                      label: '新建清单',
                      emphasized: true,
                      onTap: onCreateList,
                    ),
                  ),
                ],
              ),
            ),

            // ── 可滚动内容：收藏 / 最近看过 / 广场说明 ─────────────────
            if (SharePlazaMock.currentUser.isAdmin)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: _DrawerAdminEntry(onTap: onOpenAdmin),
              ),

            Expanded(
              child: ListView(
                key: PageStorageKey<String>(
                  'plaza-drawer-content-${shelf.name}',
                ),
                padding: const EdgeInsets.only(bottom: 8),
                children: <Widget>[
                  // 收藏 / 最近看过都收成两个入口，侧栏不再内联铺开长列表；
                  // 点进去是完整二级页（同样按档位过滤）。
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: _DrawerListCard(
                      child: Column(
                        children: <Widget>[
                          _DrawerCollectionEntry(
                            key: const ValueKey<String>(
                              'plaza-drawer-saved-entry',
                            ),
                            icon: Icons.bookmarks_outlined,
                            title: '我的收藏清单',
                            count: savedLists.length,
                            emptyText: '还没有收藏清单',
                            onTap: onOpenSavedLists,
                          ),
                          const _DrawerRowDivider(),
                          _DrawerCollectionEntry(
                            key: const ValueKey<String>(
                              'plaza-drawer-recent-entry',
                            ),
                            icon: Icons.history_rounded,
                            title: '最近看过',
                            count: recentLists.length,
                            emptyText: '还没有最近看过',
                            onTap: onOpenRecentLists,
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: _DrawerListCard(
                      child: _DrawerNotificationEntry(
                        onTap: onOpenNotifications,
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  _PlazaNotesCard(onShowNotes: onShowNotes),
                  const SizedBox(height: 16),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 侧栏账号块：头像 + 用户名 +（仅管理员）管理员徽标 + GitHub ID；整块
/// 可点进入「我的页」，右侧 chevron 暗示可点。最小高 56，满足 48 可点区。
class _DrawerAccountBlock extends StatelessWidget {
  const _DrawerAccountBlock({required this.user, required this.onTap});

  final ShareAuthor user;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String githubId = user.githubId.trim();
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey<String>('plaza-drawer-account'),
          onTap: onTap,
          borderRadius: BorderRadius.circular(14),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 2, 6),
              child: Row(
                children: <Widget>[
                  PlazaUserAvatar(
                    key: const ValueKey<String>('plaza-drawer-avatar'),
                    author: user,
                    size: 48,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Flexible(
                              child: Text(
                                user.nickname,
                                key: const ValueKey<String>(
                                  'plaza-drawer-username',
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: PlazaType.itemTitle(context).copyWith(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                  height: 1.3,
                                ),
                              ),
                            ),
                            if (user.isAdmin) ...<Widget>[
                              const SizedBox(width: 6),
                              const PlazaAdminBadge(
                                key: ValueKey<String>(
                                  'plaza-drawer-admin-badge',
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 3),
                        Text(
                          githubId.isNotEmpty
                              ? 'GitHub ID · $githubId'
                              : 'GitHub 用户',
                          key: const ValueKey<String>(
                            'plaza-drawer-user-id',
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: PlazaType.meta(context).copyWith(fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 20,
                    color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 管理员入口：仅当前用户为管理员时由上层插入；显示待处理举报数。
class _DrawerAdminEntry extends StatelessWidget {
  const _DrawerAdminEntry({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: ModerationStore.instance,
      builder: (BuildContext context, Widget? child) {
        final int pending = ModerationStore.instance.pendingReportCount;
        return Material(
          color: cs.surfaceContainer,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: cs.outlineVariant),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const ValueKey<String>('plaza-drawer-admin'),
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 56),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
                child: Row(
                  children: <Widget>[
                    Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: cs.primaryContainer,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(
                        Icons.admin_panel_settings_outlined,
                        size: 18,
                        color: cs.onPrimaryContainer,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            '管理',
                            style: PlazaType.itemTitle(context).copyWith(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '举报 · 下架 · 封禁',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: PlazaType.meta(context)
                                .copyWith(fontSize: 11.5),
                          ),
                        ],
                      ),
                    ),
                    if (pending > 0) ...<Widget>[
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: cs.errorContainer,
                          borderRadius: BorderRadius.circular(PlazaRadius.pill),
                        ),
                        child: Text(
                          '待处理 $pending',
                          key: const ValueKey<String>(
                            'plaza-drawer-admin-pending',
                          ),
                          style: PlazaType.badge(
                            context,
                            color: cs.onErrorContainer,
                          ).copyWith(fontSize: 10.5),
                        ),
                      ),
                      const SizedBox(width: 4),
                    ],
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 20,
                      color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 收藏 / 最近看过的入口行：只显示标题、数量或空态提示，点开二级列表页。
class _DrawerCollectionEntry extends StatelessWidget {
  const _DrawerCollectionEntry({
    super.key,
    required this.icon,
    required this.title,
    required this.count,
    required this.emptyText,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final int count;
  final String emptyText;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 56),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
          child: Row(
            children: <Widget>[
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: cs.secondaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, size: 18, color: cs.onSecondaryContainer),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: PlazaType.itemTitle(context).copyWith(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      count > 0 ? '$count 份 · 点开查看全部' : emptyText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: PlazaType.meta(context).copyWith(fontSize: 11.5),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: cs.onSurfaceVariant.withValues(alpha: 0.7),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 通知入口行：与「我的收藏清单 / 最近看过」同级的目的页入口。
///
/// 未读时显示数量和角标；没有未读也保留入口（可回看历史），不隐藏整行。
class _DrawerNotificationEntry extends StatelessWidget {
  const _DrawerNotificationEntry({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: PlazaNotificationStore.instance,
      builder: (BuildContext context, Widget? _) {
        final int unread = PlazaNotificationStore.instance.unreadCount;
        return InkWell(
          key: const ValueKey<String>('plaza-drawer-notifications'),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
              child: Row(
                children: <Widget>[
                  Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      color: cs.secondaryContainer,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      Icons.notifications_none_rounded,
                      size: 18,
                      color: cs.onSecondaryContainer,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          '通知',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: PlazaType.itemTitle(context).copyWith(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          unread > 0 ? '$unread 条未读 · 点开查看' : '暂无未读通知',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: PlazaType.meta(
                            context,
                          ).copyWith(fontSize: 11.5),
                        ),
                      ],
                    ),
                  ),
                  if (unread > 0) ...<Widget>[
                    Container(
                      key: const ValueKey<String>(
                        'plaza-drawer-notifications-badge',
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: cs.errorContainer,
                        borderRadius: BorderRadius.circular(PlazaRadius.pill),
                      ),
                      child: Text(
                        '$unread',
                        style: PlazaType.badge(
                          context,
                          color: cs.onErrorContainer,
                        ).copyWith(fontSize: 10.5),
                      ),
                    ),
                    const SizedBox(width: 4),
                  ],
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 20,
                    color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 区块内容卡：surfaceContainer + 细描边 + 16 圆角，无重阴影。
class _DrawerListCard extends StatelessWidget {
  const _DrawerListCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surfaceContainer,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: cs.outlineVariant.withValues(alpha: 0.75),
          width: 0.7,
        ),
      ),
      child: child,
    );
  }
}

class _DrawerRowDivider extends StatelessWidget {
  const _DrawerRowDivider();

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Divider(
      height: 1,
      thickness: 0.6,
      indent: 52,
      endIndent: 10,
      color: cs.outlineVariant.withValues(alpha: 0.55),
    );
  }
}

/// 「广场说明」短卡（3 条产品口径）+「发布须知」按钮（调用现有浮层）。
class _PlazaNotesCard extends StatelessWidget {
  const _PlazaNotesCard({required this.onShowNotes});

  final VoidCallback onShowNotes;

  static const List<String> _points = <String>[
    '全年龄档只展示标记为全年龄的条目；混合清单会自动筛掉 R18 条目，'
        'R18 内容仅在开启 R18 开关后出现。',
    '清单只整理收藏，不托管漫画图片或文件本身。',
    '草稿保存在本机，发布前不会上传；只有你确认发布后才会公开到广场。',
  ];

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Container(
        key: const ValueKey<String>('plaza-drawer-notes-card'),
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 6),
        decoration: BoxDecoration(
          color: cs.surfaceContainer,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: cs.outlineVariant.withValues(alpha: 0.75),
            width: 0.7,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.info_outline_rounded, size: 16, color: cs.primary),
                const SizedBox(width: 6),
                Text(
                  '广场说明',
                  style: PlazaType.sectionTitle(context).copyWith(
                    fontSize: 15,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            for (final String point in _points)
              Padding(
                padding: const EdgeInsets.only(bottom: 6, right: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Container(
                        width: 4,
                        height: 4,
                        decoration: BoxDecoration(
                          color: cs.primary,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        point,
                        style: PlazaType.bodySmall(
                          context,
                          color: cs.onSurfaceVariant,
                        ).copyWith(fontSize: 12, height: 1.5),
                      ),
                    ),
                  ],
                ),
              ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                key: const ValueKey<String>('plaza-drawer-notes-button'),
                onPressed: onShowNotes,
                icon: const Icon(Icons.menu_book_outlined, size: 16),
                label: const Text('发布须知'),
                style: TextButton.styleFrom(
                  foregroundColor: cs.primary,
                  minimumSize: const Size(48, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  tapTargetSize: MaterialTapTargetSize.padded,
                  textStyle: PlazaType.action(context, color: cs.primary),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 快捷入口：48 高、整块可点；只展示图标 + 文案，不做假跳转。
class _DrawerQuickEntry extends StatelessWidget {
  const _DrawerQuickEntry({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.emphasized = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  /// 「新建清单」用主容器色，和「我的清单」拉开主次。
  final bool emphasized;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Color background =
        emphasized ? cs.primaryContainer : cs.surfaceContainerHigh;
    final Color foreground = emphasized ? cs.onPrimaryContainer : cs.onSurface;
    return Material(
      color: background,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                Icon(icon, size: 18, color: foreground),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: PlazaType.action(context, color: foreground),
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
