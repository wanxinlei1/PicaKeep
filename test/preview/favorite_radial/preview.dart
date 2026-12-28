// PicaKeep「长按收藏按钮 → 交互轮盘」可交互预览入口。
//
// 设计台 / dart_live 打开方式：
//   projectDir = <项目根>
//   mode       = interactive
//   target     = test/preview/favorite_radial/preview.dart
//   kind/size  = app / 390x844（默认）
//
// 入口是独立的 MaterialApp，不初始化主工程任何业务单例；只模拟详情页
// 操作栏的收藏按钮，长按它弹出 lib/components/radial_action_menu.dart 的
// 环形轮盘，选中后漂一条 SnackBar + 页面内"最近一次选择"，方便确认回调。
library;

import 'package:flutter/material.dart';
import 'package:picakeep/components/radial_action_menu.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(buildFavoriteRadialPreviewApp());
}

/// 预览根 widget。抽成公开函数方便预览宿主 / 冒烟测试复用同一入口。
Widget buildFavoriteRadialPreviewApp() => const _FavoriteRadialPreviewApp();

class _FavoriteRadialPreviewApp extends StatefulWidget {
  const _FavoriteRadialPreviewApp();

  @override
  State<_FavoriteRadialPreviewApp> createState() =>
      _FavoriteRadialPreviewAppState();
}

class _FavoriteRadialPreviewAppState extends State<_FavoriteRadialPreviewApp> {
  // 与主工程一致的种子色策略（lib/main.dart 默认 Colors.blue）。
  static final ColorScheme _lightScheme =
      ColorScheme.fromSeed(seedColor: Colors.blue);
  static final ColorScheme _darkScheme = ColorScheme.fromSeed(
    seedColor: Colors.blue,
    brightness: Brightness.dark,
  );

  ThemeMode _themeMode = ThemeMode.light;

  void _toggleTheme() {
    setState(() {
      _themeMode =
          _themeMode == ThemeMode.dark ? ThemeMode.light : ThemeMode.dark;
    });
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '长按交互轮盘',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorScheme: _lightScheme, useMaterial3: true),
      darkTheme: ThemeData(colorScheme: _darkScheme, useMaterial3: true),
      themeMode: _themeMode,
      home: _FavoriteRadialDemoPage(
        dark: _themeMode == ThemeMode.dark,
        onToggleTheme: _toggleTheme,
      ),
    );
  }
}

class _FavoriteRadialDemoPage extends StatefulWidget {
  const _FavoriteRadialDemoPage({
    required this.dark,
    required this.onToggleTheme,
  });

  final bool dark;
  final VoidCallback onToggleTheme;

  @override
  State<_FavoriteRadialDemoPage> createState() =>
      _FavoriteRadialDemoPageState();
}

class _FavoriteRadialDemoPageState extends State<_FavoriteRadialDemoPage> {
  /// 演示用的 6 个快捷动作，真实集成时由详情页按源能力拼装。
  /// 「收藏到默认夹」排第一（正上方 = 拇指最顺手方向），并做主题色强调。
  static const List<RadialAction> _actions = <RadialAction>[
    RadialAction(
      id: 'favorite-default',
      label: '默认收藏夹',
      icon: Icons.bookmark_add,
      emphasized: true,
    ),
    RadialAction(
      id: 'favorite-choose',
      label: '指定收藏夹',
      icon: Icons.create_new_folder_outlined,
    ),
    RadialAction(
      id: 'favorite-view',
      label: '查看收藏夹',
      icon: Icons.collections_bookmark_outlined,
    ),
    RadialAction(
      id: 'unfavorite-local',
      label: '取消本地收藏',
      icon: Icons.bookmark_remove_outlined,
    ),
    RadialAction(
      id: 'unfavorite-network',
      label: '取消网络收藏',
      icon: Icons.cloud_off_outlined,
      danger: true,
    ),
    RadialAction(
      id: 'copy-link',
      label: '复制链接',
      icon: Icons.link_outlined,
    ),
  ];

  bool _favorited = true;

  /// 圆环上的按钮是否显示文字；默认只在中心盘显示标题。
  bool _showItemLabels = false;
  RadialActionId? _lastChoice;

  String _labelOf(RadialActionId id) {
    for (final action in _actions) {
      if (action.id == id) return action.label;
    }
    return id;
  }

  void _handleSelected(RadialActionId id) {
    setState(() => _lastChoice = id);
    final messenger = ScaffoldMessenger.of(context);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text('你选了：${_labelOf(id)}'),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(milliseconds: 1600),
          margin: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        ),
      );
  }

  void _toast(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(milliseconds: 1100),
          margin: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Scaffold(
      backgroundColor: cs.surface,
      body: SafeArea(
        bottom: false,
        // 宽画幅兜底：预览窗口被拉成桌面比例时，内容仍按手机宽度居中显示，
        // 不会横向拉满（正常 390~440 宽的手机画幅下这层不产生任何影响）。
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Column(
              children: [
                _buildTopBar(theme),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _buildHint(theme),
                        const SizedBox(height: 18),
                        _buildCover(theme),
                        const SizedBox(height: 18),
                        _buildMeta(theme),
                        if (_lastChoice != null) ...[
                          const SizedBox(height: 18),
                          _buildLastChoice(theme),
                        ],
                      ],
                    ),
                  ),
                ),
                _buildActionBar(theme),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopBar(ThemeData theme) {
    final cs = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
      child: Row(
        children: [
          IconButton(
            onPressed: () => _toast('演示页没有上一页'),
            tooltip: '返回',
            icon: Icon(Icons.arrow_back, color: cs.onSurface),
          ),
          Expanded(
            child: Text(
              '交互轮盘 · 收藏长按',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            onPressed: widget.onToggleTheme,
            tooltip: widget.dark ? '切到亮色' : '切到暗色',
            icon: Icon(
              widget.dark
                  ? Icons.light_mode_outlined
                  : Icons.dark_mode_outlined,
              color: cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHint(ThemeData theme) {
    final cs = theme.colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: cs.primaryContainer.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.primary.withValues(alpha: 0.28)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.touch_app_outlined, size: 22, color: cs.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '长按底部「收藏」按钮试试',
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: cs.onPrimaryContainer,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '按住后往任意方向滑 → 松手执行；'
                  '按住不动抬手会留在原地，再点某项也行。'
                  '滑回中心 / 点空白 / 返回键 取消。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onPrimaryContainer.withValues(alpha: 0.78),
                    height: 1.35,
                  ),
                ),
                const SizedBox(height: 6),
                // 文字开关：只影响圆环上是否显示标签，标题始终在中心盘。
                Row(
                  children: [
                    Icon(Icons.label_outline,
                        size: 16,
                        color: cs.onPrimaryContainer.withValues(alpha: 0.7)),
                    const SizedBox(width: 6),
                    Text(
                      '显示按钮文字',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: cs.onPrimaryContainer.withValues(alpha: 0.78),
                      ),
                    ),
                    const Spacer(),
                    Switch(
                      value: _showItemLabels,
                      onChanged: (value) =>
                          setState(() => _showItemLabels = value),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCover(ThemeData theme) {
    final cs = theme.colorScheme;
    return AspectRatio(
      aspectRatio: 16 / 9,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              cs.primaryContainer,
              cs.secondaryContainer,
              cs.surfaceContainerHighest,
            ],
          ),
        ),
        child: Stack(
          children: [
            Positioned(
              right: -18,
              bottom: -26,
              child: Icon(
                Icons.auto_stories_outlined,
                size: 170,
                color: cs.onPrimaryContainer.withValues(alpha: 0.16),
              ),
            ),
            Positioned(
              left: 16,
              top: 16,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: cs.surface.withValues(alpha: 0.78),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  '演示封面 · 不联网',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            Center(
              child: Icon(
                Icons.image_outlined,
                size: 56,
                color: cs.onPrimaryContainer.withValues(alpha: 0.5),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMeta(ThemeData theme) {
    final cs = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '「长按轮盘」交互实验',
          style: theme.textTheme.headlineSmall?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          'PicaKeep · 组件预览',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 12),
        const Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _Chip(label: '收藏快捷方式'),
            _Chip(label: '6 个动作'),
            _Chip(label: '可滑动选择'),
          ],
        ),
        const SizedBox(height: 14),
        Text(
          '老版本「长按收藏 = 保存到默认夹」只是轮盘里的一项。'
          '长按后滑向「默认收藏夹」松手，就是老手感；'
          '其他动作也都在，不必再进二级菜单。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.5,
          ),
        ),
      ],
    );
  }

  Widget _buildLastChoice(ThemeData theme) {
    final cs = theme.colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Icon(Icons.check_circle_outline, size: 20, color: cs.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '最近一次选择：${_labelOf(_lastChoice!)}（$_lastChoice）',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurface,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildActionBar(ThemeData theme) {
    final cs = theme.colorScheme;
    final actions = <Widget>[
      _DemoIconAction(
        icon: Icons.play_circle_outline,
        label: '从头开始',
        onTap: () => _toast('演示：从头开始阅读'),
      ),
      _DemoIconAction(
        icon: Icons.share_outlined,
        label: '分享',
        onTap: () => _toast('演示：分享'),
      ),
      // 真实集成的形状：长按宿主包住收藏按钮。
      RadialActionMenuHost(
        actions: _actions,
        showItemLabels: _showItemLabels,
        onSelected: _handleSelected,
        child: _DemoIconAction(
          icon: _favorited ? Icons.bookmark : Icons.bookmark_border,
          label: _favorited ? '取消收藏' : '收藏',
          active: _favorited,
          onTap: () => setState(() => _favorited = !_favorited),
        ),
      ),
      _DemoIconAction(
        icon: Icons.thumb_up_outlined,
        label: '1.2k',
        onTap: () => _toast('演示：点赞'),
      ),
      _DemoIconAction(
        icon: Icons.chat_bubble_outline,
        label: '评论',
        onTap: () => _toast('演示：评论'),
      ),
    ];
    return Container(
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        border: Border(
          top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.5)),
        ),
      ),
      padding: const EdgeInsets.only(top: 10),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            for (final action in actions) Expanded(child: action),
          ],
        ),
      ),
    );
  }
}

class _Chip extends StatelessWidget {
  const _Chip({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: cs.secondaryContainer.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: cs.onSecondaryContainer,
        ),
      ),
    );
  }
}

/// 详情页操作栏图标动作（无圆框图标 + 下方小标签），与线上详情页同形。
class _DemoIconAction extends StatelessWidget {
  const _DemoIconAction({
    required this.icon,
    required this.label,
    this.onTap,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final color = active ? cs.primary : cs.onSurface.withValues(alpha: 0.7);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(40),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 24, color: color),
            const SizedBox(height: 4),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(color: color),
            ),
          ],
        ),
      ),
    );
  }
}
