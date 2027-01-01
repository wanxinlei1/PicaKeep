/// 用户页（「我的页」与别人的用户页共用）。
///
/// 侧栏账号块整块点击 → 自己的「我的页」；清单详情作者行整块点击 → 该清单
/// 作者的「用户页」。两者只有标题/身份不同，布局一致：
/// * 头像（柔和渐变首字）、昵称、管理员徽标（仅管理员显示）、GitHub ID、
///   签名；
/// * 「发布的清单 N / 收录条目 M」——都只按当前档位可见范围统计，不泄露
///   全年龄档下被隐藏的条目数；
/// * 该用户在当前档位可见的已发布清单（复用 [ShareListCard]），点开进浏览
///   详情；没有可见清单时给空态。这里不提供编辑入口（编辑只在「我的清单」）。
library;

import 'package:flutter/material.dart';

import '../mock_data.dart';
import '../moderation_store.dart';
import '../models.dart';
import '../routes.dart';
import '../tokens.dart';
import '../widgets/moderation_notice.dart';
import '../widgets/share_list_card.dart';
import '../widgets/user_identity.dart';

/// 打开用户页：`user` 为要展示的用户（当前登录用户即「我的页」）。
Route<void> buildUserProfileRoute({
  required ShareAuthor user,
  required ShareShelf shelf,
}) =>
    MaterialPageRoute<void>(
      builder: (BuildContext context) =>
          UserProfilePage(user: user, shelf: shelf),
    );

class UserProfilePage extends StatelessWidget {
  const UserProfilePage({
    super.key,
    required this.user,
    required this.shelf,
  });

  final ShareAuthor user;
  final ShareShelf shelf;

  bool get _isSelf => _sameUser(user, SharePlazaMock.currentUser);

  static bool _sameUser(ShareAuthor a, ShareAuthor b) {
    if (a.githubId.isNotEmpty && b.githubId.isNotEmpty) {
      return a.githubId == b.githubId;
    }
    return a.nickname == b.nickname;
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: ModerationStore.instance,
      builder: (BuildContext context, Widget? child) {
        final ColorScheme cs = Theme.of(context).colorScheme;
        final ModerationStore store = ModerationStore.instance;
        final BannedUserInfo? banned = store.bannedUserFor(user);
        // 只展示当前档位可见、且未被下架/作者未被封禁的已发布清单；全年龄档下
        // R18-only 清单不会出现在用户页，也不计入统计。
        final List<ShareList> published = <ShareList>[
          for (final ShareList list in SharePlazaMock.lists)
            if (_sameUser(list.author, user) &&
                list.isVisibleOn(shelf) &&
                store.isListPubliclyVisible(list))
              list,
        ];
        final int entryCount = published.fold<int>(
          0,
          (int sum, ShareList list) => sum + list.visibleCount(shelf),
        );

        return Scaffold(
          key: const ValueKey<String>('user-profile-page'),
          backgroundColor: cs.surface,
          body: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints:
                    const BoxConstraints(maxWidth: plazaContentMaxWidth),
                child: Column(
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(4, 0, 8, 0),
                      child: SizedBox(
                        height: 48,
                        child: Row(
                          children: <Widget>[
                            IconButton(
                              key: const ValueKey<String>('user-profile-back'),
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
                                _isSelf ? '我的页' : '用户页',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: PlazaType.pageTitle(context),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    Expanded(
                      child: ListView(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                        children: <Widget>[
                          if (banned != null) ...<Widget>[
                            ModerationNoticeCard(
                              key: const ValueKey<String>(
                                'user-profile-banned-notice',
                              ),
                              icon: Icons.block_rounded,
                              title: '该用户已被封禁',
                              subtitle:
                                  '${user.nickname} · GitHub ID · ${user.githubId}',
                              note: banned.note,
                            ),
                            const SizedBox(height: 14),
                          ],
                          _ProfileHeader(
                            user: user,
                            isSelf: _isSelf,
                            publishedCount:
                                banned == null ? published.length : 0,
                            entryCount: banned == null ? entryCount : 0,
                            hideStats: banned != null,
                          ),
                          if (banned == null) ...<Widget>[
                            const SizedBox(height: PlazaSpace.xl),
                            _ProfileSectionHeader(count: published.length),
                            const SizedBox(height: 10),
                            if (published.isEmpty)
                              _ProfileEmpty(isSelf: _isSelf)
                            else
                              for (int i = 0;
                                  i < published.length;
                                  i++) ...<Widget>[
                                if (i > 0) const SizedBox(height: 12),
                                ShareListCard(
                                  key: ValueKey<String>(
                                    'user-profile-list-${published[i].id}',
                                  ),
                                  list: published[i],
                                  shelf: shelf,
                                  onOpenDetail: () {
                                    Navigator.of(context).push<void>(
                                      SharePlazaRoutes.listDetail(
                                        list: published[i],
                                        shelf: shelf,
                                      ),
                                    );
                                  },
                                ),
                              ],
                          ] else ...<Widget>[
                            const SizedBox(height: PlazaSpace.xl),
                            Text(
                              '该用户发布的清单暂不可浏览。',
                              textAlign: TextAlign.center,
                              style: PlazaType.meta(context),
                            ),
                          ],
                        ],
                      ),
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

class _ProfileHeader extends StatelessWidget {
  const _ProfileHeader({
    required this.user,
    required this.isSelf,
    required this.publishedCount,
    required this.entryCount,
    this.hideStats = false,
  });

  final ShareAuthor user;
  final bool isSelf;
  final int publishedCount;
  final int entryCount;
  final bool hideStats;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String signature = user.signature.trim();
    final String githubId = user.githubId.trim();
    return Container(
      key: const ValueKey<String>('user-profile-card'),
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 16),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              PlazaUserAvatar(
                key: const ValueKey<String>('user-profile-avatar'),
                author: user,
                size: 64,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            user.nickname,
                            key: const ValueKey<String>(
                              'user-profile-username',
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: PlazaType.pageTitle(context).copyWith(
                              fontSize: 21,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        if (user.isAdmin) ...<Widget>[
                          const SizedBox(width: 8),
                          const PlazaAdminBadge(
                            key: ValueKey<String>(
                              'user-profile-admin-badge',
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 5),
                    Text(
                      githubId.isNotEmpty
                          ? 'GitHub ID · $githubId'
                          : 'GitHub 用户',
                      key: const ValueKey<String>('user-profile-id'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: PlazaType.meta(context).copyWith(fontSize: 12),
                    ),
                    if (signature.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 10),
                      Text(
                        signature,
                        key: const ValueKey<String>(
                          'user-profile-signature',
                        ),
                        style: PlazaType.bodySmall(
                          context,
                          color: cs.onSurface,
                        ).copyWith(fontSize: 13, height: 1.55),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          if (!hideStats) ...<Widget>[
            const SizedBox(height: 16),
            Divider(height: 1, color: cs.outlineVariant),
            const SizedBox(height: 12),
            Row(
              children: <Widget>[
                Expanded(
                  child: _ProfileStat(
                    key: const ValueKey<String>('user-profile-published-count'),
                    icon: Icons.auto_stories_outlined,
                    label: isSelf ? '我发布的清单' : '发布的清单',
                    value: publishedCount,
                  ),
                ),
                Container(
                  width: 1,
                  height: 30,
                  color: cs.outlineVariant,
                ),
                Expanded(
                  child: _ProfileStat(
                    key: const ValueKey<String>('user-profile-entry-count'),
                    icon: Icons.menu_book_outlined,
                    label: '收录条目',
                    value: entryCount,
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _ProfileStat extends StatelessWidget {
  const _ProfileStat({
    super.key,
    required this.icon,
    required this.label,
    required this.value,
  });

  final IconData icon;
  final String label;
  final int value;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        Icon(icon, size: 16, color: cs.onSurfaceVariant),
        const SizedBox(width: 6),
        Text(
          '$label ',
          style: PlazaType.meta(context).copyWith(fontSize: 11.5),
        ),
        Text(
          '$value',
          style: PlazaType.meta(
            context,
            color: cs.onSurface,
            fontWeight: FontWeight.w700,
          ).copyWith(fontSize: 13),
        ),
      ],
    );
  }
}

class _ProfileSectionHeader extends StatelessWidget {
  const _ProfileSectionHeader({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Row(
      children: <Widget>[
        Container(
          width: 3,
          height: 15,
          decoration: BoxDecoration(
            color: cs.primary,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 8),
        Text('发布的清单', style: PlazaType.sectionTitle(context)),
        const Spacer(),
        Text(
          '共 $count 份',
          key: const ValueKey<String>('user-profile-list-count'),
          style: PlazaType.meta(context).copyWith(fontSize: 12),
        ),
      ],
    );
  }
}

class _ProfileEmpty extends StatelessWidget {
  const _ProfileEmpty({required this.isSelf});

  final bool isSelf;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey<String>('user-profile-empty'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(20, 28, 20, 28),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.card),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        children: <Widget>[
          Icon(Icons.auto_stories_outlined,
              size: 28, color: cs.onSurfaceVariant),
          const SizedBox(height: 10),
          Text(
            isSelf ? '你还没有发布过清单。' : '这里还没有可浏览的已发布清单。',
            textAlign: TextAlign.center,
            style: PlazaType.body(context, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}
