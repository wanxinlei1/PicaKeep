/// 用户身份小部件：柔和渐变首字头像 + 管理员徽标（侧栏 / 用户页共用）。
///
/// 头像沿用侧栏既有观感：圆形、primaryContainer → secondaryContainer 渐变、
/// 细描边、昵称首字；真实实现换成 GitHub `avatar_url`，首字仅作加载失败回退。
/// 管理员徽标只在 `author.isAdmin == true` 时出现，普通用户不带任何标识。
library;

import 'package:flutter/material.dart';

import '../models.dart';
import '../tokens.dart';

class PlazaUserAvatar extends StatelessWidget {
  const PlazaUserAvatar({
    super.key,
    required this.author,
    this.size = 48,
  });

  final ShareAuthor author;
  final double size;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    final String name = author.nickname.trim();
    final String initial =
        name.isEmpty ? '?' : String.fromCharCode(name.runes.first);
    return ExcludeSemantics(
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: <Color>[cs.primaryContainer, cs.secondaryContainer],
          ),
          border: Border.all(
            color: cs.outlineVariant.withValues(alpha: 0.9),
            width: 1,
          ),
        ),
        child: Text(
          initial,
          maxLines: 1,
          style: (theme.textTheme.titleMedium ?? const TextStyle()).copyWith(
            fontSize: size * 0.42,
            fontWeight: FontWeight.w700,
            height: 1.0,
            color: cs.onPrimaryContainer,
          ),
        ),
      ),
    );
  }
}

/// 管理员身份徽标；普通用户不显示。
class PlazaAdminBadge extends StatelessWidget {
  const PlazaAdminBadge({super.key});

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      height: 22,
      padding: const EdgeInsets.only(left: 6, right: 8),
      decoration: BoxDecoration(
        color: cs.primaryContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            Icons.admin_panel_settings_outlined,
            size: 13,
            color: cs.onPrimaryContainer,
          ),
          const SizedBox(width: 3),
          Text(
            '管理员',
            maxLines: 1,
            style: PlazaType.badge(
              context,
              color: cs.onPrimaryContainer,
            ).copyWith(fontSize: 10.5, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}
