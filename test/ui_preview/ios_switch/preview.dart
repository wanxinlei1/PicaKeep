// PicaKeep「I/O 圆形开关」组件可交互预览入口。
//
// 设计台 / dart_live 打开方式（实测有效的参数组合）：
//   projectDir = <项目根>
//   mode       = interactive
//   target     = test/ui_preview/ios_switch/preview.dart
//   kind       = app
//   size       = 390x844
//   viewport   = 390x844   ← 必须显式给，否则桌面窗口按自身尺寸出图（实测 1265x683）
//
// 入口是独立 MaterialApp，不初始化主工程任何业务单例；只演示正式组件
// `lib/components/circular_iot_toggle.dart` 里的 `CircularIotToggle`
// （2026-12-09 从同目录搬进 lib/components，逻辑未改；同目录 `ios_switch.dart`
// 已改为该文件的 re-export，仅为兼容旧 import 而保留）。
// 页面里的「参数面板」都是预览专属，组件自身不含任何开关状态。
//
// 文件名刻意不以 _test.dart 结尾：本文件是 flutter run / dart_live 的入口。
// 本目录下 ios_switch_test.dart 是 flutter test 用例，不能当入口（依赖
// WidgetTester），所以两套东西分开放。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:picakeep/components/circular_iot_toggle.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(buildCircularIotTogglePreviewApp());
}

/// 预览根 widget。抽成公开函数，方便换宿主复用时走同一个入口。
Widget buildCircularIotTogglePreviewApp() => const _CircularIotPreviewApp();

class _CircularIotPreviewApp extends StatefulWidget {
  const _CircularIotPreviewApp();

  @override
  State<_CircularIotPreviewApp> createState() => _CircularIotPreviewAppState();
}

class _CircularIotPreviewAppState extends State<_CircularIotPreviewApp> {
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
      _themeMode = _themeMode == ThemeMode.dark ? ThemeMode.light : ThemeMode.dark;
    });
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'I/O 圆形开关',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorScheme: _lightScheme, useMaterial3: true),
      darkTheme: ThemeData(colorScheme: _darkScheme, useMaterial3: true),
      themeMode: _themeMode,
      home: _CircularIotDemoPage(onToggleTheme: _toggleTheme),
    );
  }
}

/// 可选的强调色。null 表示跟随主题 primary，其余是常见品牌 / iOS 系统色。
class _AccentChoice {
  const _AccentChoice(this.label, this.color);

  final String label;
  final Color? color;

  Color resolve(ColorScheme cs) => color ?? cs.primary;
}

const List<_AccentChoice> _accentChoices = <_AccentChoice>[
  _AccentChoice('iOS 绿', Color(0xFF34C759)),
  _AccentChoice('跟随主题', null),
  _AccentChoice('iOS 蓝', Color(0xFF007AFF)),
  _AccentChoice('I/O 橙', Color(0xFFFF6A00)),
  _AccentChoice('iOS 紫', Color(0xFFAF52DE)),
];

class _CircularIotDemoPage extends StatefulWidget {
  const _CircularIotDemoPage({required this.onToggleTheme});

  final VoidCallback onToggleTheme;

  @override
  State<_CircularIotDemoPage> createState() => _CircularIotDemoPageState();
}

class _CircularIotDemoPageState extends State<_CircularIotDemoPage> {
  /// 主演示开关。
  bool _hero = false;

  /// 四档尺寸的开关状态。
  final Map<double, bool> _bySize = <double, bool>{
    for (final size in CircularIotToggleSize.presets) size: false,
  };

  /// 缩略 demo 状态（预览面板内的状态开关）。
  bool _previewOnly = true;
  bool _demoDrag = true;
  bool _demoPulse = true;
  bool _demoGlow = true;
  bool _demoDisabled = false;

  int _accentIndex = 0;

  /// 最近 5 条回调日志，用来看连点是不是每一下都生效。
  final List<_ToggleLog> _logs = <_ToggleLog>[];

  int _callCount = 0;

  /// 「连点 5 次」正在跑：期间禁用按钮，避免叠加多轮简历。
  bool _burstRunning = false;
  Timer? _burstTimer;

  @override
  void dispose() {
    // 定时器必须随页面销毁一起取消，否则窗口关闭后仍会回调已 dispose 的 State。
    _burstTimer?.cancel();
    super.dispose();
  }

  /// 真实连点：每隔 130ms 翻一次状态，共 5 次。
  ///
  /// 为什么要用定时器而不是在一个 setState 里循环：
  /// 循环翻转只在**一次**重建里改变最终值，组件只会收到 1 次 onChanged，
  /// 根本走不到"动画从当前进度续跑"这条路径，等于没测。定时器让每次翻转都
  /// 落在独立的帧上，组件会真的收到 5 次 onChanged，动画被打断 4 次。
  void _burst() {
    setState(() => _burstRunning = true);
    var remaining = 5;
    void tick() {
      if (!mounted) {
        _burstTimer?.cancel();
        return;
      }
      setState(() {
        _hero = !_hero;
        _callCount += 1;
        _logs.insert(
          0,
          _ToggleLog(
            seq: _callCount,
            source: '连点 ${5 - remaining + 1}/5',
            value: _hero,
            at: DateTime.now(),
          ),
        );
        if (_logs.length > 5) _logs.removeLast();
        remaining -= 1;
        if (remaining <= 0) _burstRunning = false;
      });
      if (remaining > 0) {
        _burstTimer = Timer(const Duration(milliseconds: 130), tick);
      } else {
        _burstTimer = null;
      }
    }

    _burstTimer = Timer(const Duration(milliseconds: 130), tick);
  }

  void _record(String source, bool value) {
    setState(() {
      _callCount += 1;
      _logs.insert(
        0,
        _ToggleLog(
          seq: _callCount,
          source: source,
          value: value,
          at: DateTime.now(),
        ),
      );
      if (_logs.length > 5) _logs.removeLast();
    });
  }

  _AccentChoice get _accent => _accentChoices[_accentIndex];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: cs.surface,
      body: SafeArea(
        bottom: false,
        // 宽画幅兜底：桌面窗口被拉宽时内容仍按手机宽度居中。
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildTopBar(theme),
                  const SizedBox(height: 4),
                  _buildHeroCard(theme),
                  const SizedBox(height: 16),
                  _buildSectionTitle(theme, '尺寸档位', '四档同比例，热区不少于 48dp'),
                  const SizedBox(height: 10),
                  _buildSizeStrip(theme),
                  const SizedBox(height: 18),
                  _buildSectionTitle(theme, '参数面板', '面板里的小开关本身也是组件'),
                  const SizedBox(height: 10),
                  _buildParameterPanel(theme, dark),
                  const SizedBox(height: 18),
                  _buildLogPanel(theme),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopBar(ThemeData theme) {
    final cs = theme.colorScheme;
    return Row(
      children: [
        Icon(Icons.radio_button_unchecked, size: 20, color: cs.primary),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            'I/O 圆形开关 · 组件预览',
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
            overflow: TextOverflow.ellipsis,
          ),
        ),
        IconButton(
          onPressed: widget.onToggleTheme,
          tooltip: theme.brightness == Brightness.dark ? '切到亮色' : '切到暗色',
          icon: Icon(
            theme.brightness == Brightness.dark
                ? Icons.light_mode_outlined
                : Icons.dark_mode_outlined,
            color: cs.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Widget _buildHeroCard(ThemeData theme) {
    final cs = theme.colorScheme;
    const size = CircularIotToggleSize.display;
    final accent = _accent.resolve(cs);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Column(
        children: [
          SizedBox(
            height: size + 24,
            child: Center(
              child: CircularIotToggle(
                value: _hero,
                onChanged: _demoDisabled
                    ? null
                    : (value) {
                        setState(() => _hero = value);
                        _record('主演示', value);
                      },
                size: size,
                accentColor: _accent.color,
                enableHaptics: true,
                enablePressPulse: _demoPulse,
                enableGlow: _demoGlow,
                enableDrag: _demoDrag,
                hitTarget: size + 12,
                semanticLabel: '主演示开关',
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            _hero ? '已开启' : '已关闭',
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
              color: _hero ? accent : cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '点按切换；按住上下拖：上拖开、下拖关，松手回弹',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.35,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionTitle(ThemeData theme, String title, String hint) {
    final cs = theme.colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Text(
          title,
          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            hint,
            style: theme.textTheme.labelSmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
            textAlign: TextAlign.end,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }

  Widget _buildSizeStrip(ThemeData theme) {
    final cs = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          for (final size in CircularIotToggleSize.presets)
            Expanded(
              child: Column(
                children: [
                  SizedBox(
                    height: CircularIotToggleSize.display + 4,
                    child: Center(
                      child: CircularIotToggle(
                        value: _bySize[size]!,
                        onChanged: _demoDisabled
                            ? null
                            : (value) {
                                setState(() => _bySize[size] = value);
                                _record('${size.toInt()}dp', value);
                              },
                        size: size,
                        accentColor: _accent.color,
                        enablePressPulse: _demoPulse,
                        enableGlow: _demoGlow,
                        enableDrag: _demoDrag,
                        semanticLabel: '${size.toInt()} 尺寸开关',
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    size == CircularIotToggleSize.display
                        ? '${size.toInt()} 展示'
                        : '${size.toInt()}',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildParameterPanel(ThemeData theme, bool dark) {
    final cs = theme.colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: dark
            ? cs.surfaceContainerHighest.withValues(alpha: 0.55)
            : cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.35)),
      ),
      child: Column(
        children: [
          _ToggleRow(
            title: '演示用开关（预览专属）',
            subtitle: '这一行的小开关用于验证 44 档位的行内形态',
            value: _previewOnly,
            accent: _accent.color,
            onChanged: (v) => setState(() => _previewOnly = v),
          ),
          _Divider(theme),
          _OptionRow(
            title: '强调色',
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (int i = 0; i < _accentChoices.length; i++) ...[
                    _AccentChip(
                      choice: _accentChoices[i],
                      selected: i == _accentIndex,
                      resolved: _accentChoices[i].resolve(cs),
                      onTap: () => setState(() => _accentIndex = i),
                    ),
                    if (i != _accentChoices.length - 1) const SizedBox(width: 8),
                  ],
                ],
              ),
            ),
          ),
          _Divider(theme),
          _SwitchRow(
            title: '点击脉冲',
            subtitle: '开启后点按有 1.06 → 1.0 的轻微回缩',
            value: _demoPulse,
            accent: _accent.color,
            onChanged: (v) => setState(() => _demoPulse = v),
          ),
          _Divider(theme),
          _SwitchRow(
            title: '外圈光晕',
            subtitle: '开启态在外环外沿留一层柔光',
            value: _demoGlow,
            accent: _accent.color,
            onChanged: (v) => setState(() => _demoGlow = v),
          ),
          _Divider(theme),
          _SwitchRow(
            title: '允许拖拽',
            subtitle: '关闭后只响应点击，便于对照',
            value: _demoDrag,
            accent: _accent.color,
            onChanged: (v) => setState(() => _demoDrag = v),
          ),
          _Divider(theme),
          _SwitchRow(
            title: '禁用态',
            subtitle: '整体压到 38%，不响应手势',
            value: _demoDisabled,
            accent: _accent.color,
            onChanged: (v) => setState(() => _demoDisabled = v),
          ),
          _Divider(theme),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '连点测试：快速点 5 次主演示开关，检查每次切换都生效且动画从当前进度续跑',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.35,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton.tonal(
                  onPressed: _demoDisabled || _burstRunning ? null : _burst,
                  child: Text(_burstRunning ? '连点中…' : '连点 5 次'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLogPanel(ThemeData theme) {
    final cs = theme.colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.receipt_long_outlined, size: 18, color: cs.primary),
              const SizedBox(width: 8),
              Text(
                '回调日志 · 最近 5 条（共 $_callCount 次）',
                style: theme.textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (_logs.isEmpty)
            Text(
              '还没有回调：点一下上面的开关试试',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            )
          else
            for (final log in _logs)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  children: [
                    SizedBox(
                      width: 34,
                      child: Text(
                        '#${log.seq}',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        log.source,
                        style: theme.textTheme.bodySmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(
                      log.value ? 'on' : 'off',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: log.value
                            ? _accent.resolve(cs)
                            : cs.onSurfaceVariant,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(width: 10),
                    SizedBox(
                      width: 76,
                      child: Text(
                        '${log.at.hour.toString().padLeft(2, '0')}:'
                        '${log.at.minute.toString().padLeft(2, '0')}:'
                        '${log.at.second.toString().padLeft(2, '0')}'
                        '.${(log.at.millisecond ~/ 10).toString().padLeft(2, '0')}',
                        textAlign: TextAlign.end,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }
}

class _ToggleLog {
  const _ToggleLog({
    required this.seq,
    required this.source,
    required this.value,
    required this.at,
  });

  final int seq;
  final String source;
  final bool value;
  final DateTime at;
}

class _Divider extends StatelessWidget {
  const _Divider(this.theme);

  final ThemeData theme;

  @override
  Widget build(BuildContext context) {
    return Divider(
      height: 1,
      thickness: 1,
      indent: 16,
      endIndent: 16,
      color: theme.colorScheme.outlineVariant.withValues(alpha: 0.4),
    );
  }
}

/// 用组件本身做行内开关的行：左侧标题 + 副标题，右侧 44 档位开关。
class _ToggleRow extends StatelessWidget {
  const _ToggleRow({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.accent,
    required this.onChanged,
  });

  final String title;
  final String subtitle;
  final bool value;
  final Color? accent;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.3,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          CircularIotToggle(
            value: value,
            onChanged: onChanged,
            size: CircularIotToggleSize.compact,
            accentColor: accent,
            enableDrag: false,
            semanticLabel: title,
          ),
        ],
      ),
    );
  }
}

/// 参数开关行：文字 + 预览页自带的标准 M3 Switch（避免参数面板本身也用
/// 组件而绕成「开关控制开关」的认知负担）。
class _SwitchRow extends StatelessWidget {
  const _SwitchRow({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.accent,
    required this.onChanged,
  });

  final String title;
  final String subtitle;
  final bool value;
  final Color? accent;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 12, 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: theme.textTheme.bodyMedium),
                Text(
                  subtitle,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          Switch(
            value: value,
            onChanged: onChanged,
            activeThumbColor: accent ?? cs.primary,
          ),
        ],
      ),
    );
  }
}

class _OptionRow extends StatelessWidget {
  const _OptionRow({required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          child,
        ],
      ),
    );
  }
}

class _AccentChip extends StatelessWidget {
  const _AccentChip({
    required this.choice,
    required this.selected,
    required this.resolved,
    required this.onTap,
  });

  final _AccentChoice choice;
  final bool selected;
  final Color resolved;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(20),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? resolved.withValues(alpha: 0.14)
              : cs.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: selected ? resolved : cs.outlineVariant,
            width: selected ? 1.4 : 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 12,
              height: 12,
              decoration: BoxDecoration(
                color: resolved,
                shape: BoxShape.circle,
                border: Border.all(
                  color: cs.onSurface.withValues(alpha: 0.15),
                ),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              choice.label,
              style: theme.textTheme.labelMedium?.copyWith(
                color: selected ? resolved : cs.onSurface,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}