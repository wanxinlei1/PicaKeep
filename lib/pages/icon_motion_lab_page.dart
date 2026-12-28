import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:picakeep/components/favorite_fill_glyph.dart';

/// 图标动效实验室（**测试专用入口**，不参与业务流程）。
///
/// 一页并列展示「收藏轻提示」的四种填充动效方案，共用同一个进度，
/// 因此可以同时播放、横向对比。参数与
/// `041-计划-通用轻提示收藏图标填充动效` 对齐：
/// - 时长与真实轻提示同源（`favoriteFillDuration`，043 起为 200ms）；
/// - 胶囊脉冲 1.1x（方案 D 减到 1.05）；
/// - 图标本身不缩放（方案 B 是刻意例外，方案 D 是收缩+过冲）。
class IconMotionLabPage extends StatefulWidget {
  const IconMotionLabPage({super.key});

  @override
  State<IconMotionLabPage> createState() => _IconMotionLabPageState();
}

class _IconMotionLabPageState extends State<IconMotionLabPage>
    with SingleTickerProviderStateMixin {
  static const List<(String, Color)> _colors = <(String, Color)>[
    ('#FF3B5C', Color(0xFFFF3B5C)),
    ('#FF5407', Color(0xFFFF5407)),
    ('#FF4500', Color(0xFFFF4500)),
    ('#F4511E', Color(0xFFF4511E)),
    ('#FF6D00', Color(0xFFFF6D00)),
    ('#E53935', Color(0xFFE53935)),
    ('#D32F2F', Color(0xFFD32F2F)),
    ('#E0245E', Color(0xFFE0245E)),
  ];

  static const List<(String, String, String)> _variants =
      <(String, String, String)>[
    ('a', 'A 纯填充', '图标交叉淡入（不缩放）｜胶囊 1.0 → 1.1 → 1.0'),
    ('b', 'B 填充+弹跳', '填充 + 图标 1.0→1.14→1.0（峰值 t≈0.35）｜胶囊 1.1x'),
    ('c', 'C 填充+波纹', '填充 + 圆环 6→26dp 扩散淡出｜胶囊 1.1x'),
    ('d', 'D 收缩+过冲', '0.7 收缩 → 1.15 过冲 → 回落；填充/圆环 t=0.3 后启动｜胶囊 1.05x'),
  ];

  late final AnimationController _progress = AnimationController(
    vsync: this,
    // 与真实轻提示同源，避免"实验室里一个速度、线上另一个速度"。
    duration: favoriteFillDuration,
  );

  Color _swatch = const Color(0xFFFF3B5C);
  bool _darkPreview = false;
  bool _autoReplay = false;

  /// 043：手动调节的动效时长（毫秒），范围 200–3000，松手后重播一次。
  /// 默认取线上真实值，保证"实验室看到的节奏 = 真实提示的节奏"。
  double _durationMs = favoriteFillDuration.inMilliseconds.toDouble();

  String _durationLabel(num ms) =>
      ms < 1000 ? '${ms.round()}ms' : '${(ms / 1000).toStringAsFixed(1)}s';

  void _applyDuration(double value) {
    final ms = value.round();
    if (ms == _durationMs.round()) return;
    setState(() => _durationMs = ms.toDouble());
    // 只改「下一次播放」的时长：当前这一遍动画的 simulation 已经按旧时长
    // 生成，改 duration 不会让它变慢，所以靠 onChangeEnd 重播来预览。
    _progress.duration = Duration(milliseconds: ms);
  }

  @override
  void initState() {
    super.initState();
    _progress.value = 1;
    _progress.addStatusListener(_onStatus);
  }

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed && _autoReplay) {
      Future<void>.delayed(const Duration(milliseconds: 600), () {
        if (mounted && _autoReplay) _replay();
      });
    }
  }

  void _replay() {
    if (!mounted) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _progress.value = 1;
      return;
    }
    _progress.forward(from: 0);
  }

  @override
  void dispose() {
    _progress.removeStatusListener(_onStatus);
    _progress.dispose();
    super.dispose();
  }

  /// 把进度映射成各图层参数（与预览脚本的公式一致）。
  ({double fill, double iconScale, double ring, double capsule}) _map(
      String variant, double t) {
    switch (variant) {
      case 'a':
        return (
          fill: t,
          iconScale: 1,
          ring: -1,
          capsule: 1 + .1 * (1 - (2 * t - 1).abs()),
        );
      case 'b':
        final u = ((t - .08) / .55).clamp(0.0, 1.0);
        return (
          fill: t,
          iconScale: 1 + .14 * math.sin(math.pi * u),
          ring: -1,
          capsule: 1 + .1 * (1 - (2 * t - 1).abs()),
        );
      case 'c':
        return (
          fill: t,
          iconScale: 1,
          ring: t,
          capsule: 1 + .1 * (1 - (2 * t - 1).abs()),
        );
      default:
        const shrinkEnd = .3;
        if (t < shrinkEnd) {
          return (
            fill: 0,
            iconScale: 1 - .3 * (t / shrinkEnd),
            ring: -1,
            capsule: 1 + .05 * (1 - (2 * t - 1).abs()),
          );
        }
        final u = (t - shrinkEnd) / (1 - shrinkEnd);
        final iconScale = u < .6
            ? .7 + .45 * (u / .6)
            : 1.15 - .15 * ((u - .6) / .4);
        return (
          fill: u,
          iconScale: iconScale,
          ring: u,
          capsule: 1 + .05 * (1 - (2 * t - 1).abs()),
        );
    }
  }

  Widget _capsule(String variant) {
    final capsuleBg = _darkPreview ? const Color(0xFF272A2F) : Colors.white;
    final fg = _darkPreview ? const Color(0xFFE1E2E8) : const Color(0xFF191C20);
    return AnimatedBuilder(
      animation: _progress,
      builder: (context, _) {
        final m = _map(variant, _progress.value);
        return Transform.scale(
          scale: m.capsule,
          child: Material(
            color: capsuleBg,
            shape: const StadiumBorder(),
            elevation: 3,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  SizedBox(
                    width: 30,
                    height: 30,
                    child: Stack(
                      alignment: Alignment.center,
                      children: <Widget>[
                        if (m.ring >= 0)
                          // 圆环允许溢出 30dp 的布局盒（胶囊内边距 12dp 足够容纳），
                          // 否则最大只能画到 26dp，视觉上很弱。
                          OverflowBox(
                            maxWidth: 36,
                            maxHeight: 36,
                            child: Container(
                              width: 8 + 24 * m.ring,
                              height: 8 + 24 * m.ring,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: _swatch.withValues(
                                    alpha: (0.9 *
                                            math.pow(
                                                (1 - m.ring).clamp(0.0, 1.0),
                                                0.6))
                                        .clamp(0.0, 1.0)
                                        .toDouble(),
                                  ),
                                  width: 2.5,
                                ),
                              ),
                            ),
                          ),
                        Transform.scale(
                          scale: m.iconScale,
                          child: SizedBox(
                            width: 20,
                            height: 20,
                            child: Stack(
                              alignment: Alignment.center,
                              children: <Widget>[
                                Opacity(
                                  opacity: (1 - m.fill).clamp(0.0, 1.0),
                                  child: Icon(Icons.bookmark_border,
                                      size: 20, color: fg),
                                ),
                                Opacity(
                                  opacity: m.fill.clamp(0.0, 1.0),
                                  child: Icon(Icons.bookmark,
                                      size: 20, color: _swatch),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    '已收藏',
                    style: TextStyle(
                      color: fg,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _variantCard((String, String, String) variant) {
    final colors = Theme.of(context).colorScheme;
    final bg = _darkPreview ? const Color(0xFF12161B) : const Color(0xFFF4F6FA);
    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(variant.$2,
                  style: Theme.of(context)
                      .textTheme
                      .titleSmall
                      ?.copyWith(fontWeight: FontWeight.w700)),
              const Spacer(),
              Text(_durationLabel(_durationMs),
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      )),
            ],
          ),
          const SizedBox(height: 8),
          Container(
            height: 120,
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(12),
            ),
            alignment: Alignment.center,
            child: GestureDetector(onTap: _replay, child: _capsule(variant.$1)),
          ),
          const SizedBox(height: 8),
          Text(
            variant.$3,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: colors.onSurfaceVariant,
                  height: 1.4,
                ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('图标动效实验室'),
        actions: <Widget>[
          IconButton(
            tooltip: '全部重播',
            onPressed: _replay,
            icon: const Icon(Icons.replay),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: <Widget>[
          Text('收藏轻提示 · 四种填充动效',
              style: Theme.of(context)
                  .textTheme
                  .titleMedium
                  ?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text(
            '测试入口，不影响真实业务。四个方案共用同一条进度（当前 ${_durationLabel(_durationMs)}），点任意胶囊或右上角按钮即可同时重播。',
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: colors.onSurfaceVariant, height: 1.4),
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Text('动效时长',
                  style: Theme.of(context)
                      .textTheme
                      .labelLarge
                      ?.copyWith(fontWeight: FontWeight.w700)),
              const Spacer(),
              Text(
                _durationLabel(_durationMs),
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: colors.primary,
                      fontWeight: FontWeight.w700,
                    ),
              ),
            ],
          ),
          Slider(
            value: _durationMs,
            min: 200,
            max: 3000,
            onChanged: _applyDuration,
            // 拖动过程中只改显示值，松手才重播一次——否则每一帧都会重启
            // 动画，既看不清节奏也卡。
            onChangeEnd: (_) => _replay(),
          ),
          Text(
            '拖动后松手会重播一次。线上当前是 ${favoriteFillDuration.inMilliseconds}ms，'
            '试出想要的数值后告诉我，我再改常量。',
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: colors.onSurfaceVariant, height: 1.4),
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              FilledButton.tonalIcon(
                onPressed: _replay,
                icon: const Icon(Icons.play_arrow),
                label: const Text('全部重播'),
              ),
              const SizedBox(width: 8),
              FilterChip(
                label: const Text('自动循环'),
                selected: _autoReplay,
                onSelected: (value) {
                  setState(() => _autoReplay = value);
                  if (value) _replay();
                },
              ),
              const Spacer(),
              FilterChip(
                label: const Text('深色底'),
                selected: _darkPreview,
                onSelected: (value) => setState(() => _darkPreview = value),
              ),
            ],
          ),
          const SizedBox(height: 12),

          // 实心色
          Text('实心色',
              style: Theme.of(context)
                  .textTheme
                  .labelLarge
                  ?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: <Widget>[
              for (final entry in _colors)
                GestureDetector(
                  onTap: () {
                    setState(() => _swatch = entry.$2);
                    _replay();
                  },
                  child: Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: entry.$2,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: _swatch == entry.$2
                            ? colors.onSurface
                            : Colors.transparent,
                        width: 2,
                      ),
                    ),
                    alignment: Alignment.center,
                    child: _swatch == entry.$2
                        ? const Icon(Icons.check, color: Colors.white, size: 22)
                        : null,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '当前：${_colors.firstWhere((e) => e.$2 == _swatch, orElse: () => ('自定义', _swatch)).$1}',
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: colors.onSurfaceVariant),
          ),
          const SizedBox(height: 18),

          for (final variant in _variants) _variantCard(variant),
        ],
      ),
    );
  }
}
