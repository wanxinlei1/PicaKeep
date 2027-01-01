/// 广场的状态视图：骨架屏 / 空态 / 错误态 / 离线缓存提示。
///
/// 与清单卡同一套「索引卡」语言：自绘的纸张叠卡插画（纯 Flutter 容器 +
/// ColorScheme 派生色）、细描边、无重阴影。所有视图都在可滚动区域里，
/// 320 宽 / 矮屏不会溢出。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models.dart';
import '../tokens.dart';

// ─────────────────────────── 纸卡插画 ───────────────────────────

enum PaperArtKind { empty, error, editor }

/// 三张错落的索引卡 + 一枚状态徽章。空态 / 错误态 / 编辑器占位共用。
class PaperStatusIllustration extends StatelessWidget {
  const PaperStatusIllustration({super.key, required this.kind});

  final PaperArtKind kind;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    late final Color frontColor;
    late final Color frontInk;
    late final Color badgeBackground;
    late final Color badgeForeground;
    late final IconData badgeIcon;
    late final String semanticLabel;
    switch (kind) {
      case PaperArtKind.empty:
        frontColor = cs.primaryContainer;
        frontInk = cs.onPrimaryContainer;
        badgeBackground = cs.primary;
        badgeForeground = cs.onPrimary;
        badgeIcon = Icons.add_rounded;
        semanticLabel = '几张叠放的空白索引卡';
      case PaperArtKind.error:
        frontColor = cs.surfaceContainerLowest;
        frontInk = cs.onSurface;
        badgeBackground = cs.errorContainer;
        badgeForeground = cs.onErrorContainer;
        badgeIcon = Icons.cloud_off_outlined;
        semanticLabel = '一张没铺开的索引卡';
      case PaperArtKind.editor:
        frontColor = cs.primaryContainer;
        frontInk = cs.onPrimaryContainer;
        badgeBackground = cs.secondaryContainer;
        badgeForeground = cs.onSecondaryContainer;
        badgeIcon = Icons.edit_outlined;
        semanticLabel = '一张正在整理的索引卡';
    }

    return Semantics(
      image: true,
      label: semanticLabel,
      child: ExcludeSemantics(
        child: SizedBox(
          width: 204,
          height: 170,
          child: Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              Positioned(
                left: 56,
                top: 4,
                child: Transform.rotate(
                  angle: -0.10,
                  child: _MockIndexCard(
                    width: 112,
                    height: 140,
                    color: cs.surfaceContainerHighest,
                    ink: cs.onSurfaceVariant,
                    tone: cs.primary,
                    filled: false,
                  ),
                ),
              ),
              Positioned(
                left: 42,
                top: 12,
                child: Transform.rotate(
                  angle: 0.055,
                  child: _MockIndexCard(
                    width: 112,
                    height: 140,
                    color: cs.surfaceContainerHigh,
                    ink: cs.onSurfaceVariant,
                    tone: cs.primary,
                    filled: false,
                  ),
                ),
              ),
              Positioned(
                left: 28,
                top: 20,
                child: Transform.rotate(
                  angle: -0.012,
                  child: _MockIndexCard(
                    width: 116,
                    height: 142,
                    color: frontColor,
                    ink: frontInk,
                    tone: cs.primary,
                    filled: true,
                  ),
                ),
              ),
              Positioned(
                right: 18,
                bottom: 2,
                child: Container(
                  width: 52,
                  height: 52,
                  decoration: BoxDecoration(
                    color: badgeBackground,
                    shape: BoxShape.circle,
                    border: Border.all(color: cs.surface, width: 3),
                  ),
                  child: Icon(badgeIcon, size: 24, color: badgeForeground),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MockIndexCard extends StatelessWidget {
  const _MockIndexCard({
    required this.width,
    required this.height,
    required this.color,
    required this.ink,
    required this.tone,
    required this.filled,
  });

  final double width;
  final double height;
  final Color color;
  final Color ink;
  final Color tone;
  final bool filled;

  Widget _bar(Color c, double w, double h) => Container(
        width: w,
        height: h,
        decoration: BoxDecoration(
          color: c,
          borderRadius: BorderRadius.circular(999),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      height: height,
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: ink.withValues(alpha: 0.16)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: tone.withValues(alpha: filled ? 0.85 : 0.35),
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
              _bar(
                tone.withValues(alpha: filled ? 0.55 : 0.25),
                22,
                4,
              ),
            ],
          ),
          const SizedBox(height: 14),
          _bar(ink.withValues(alpha: filled ? 0.62 : 0.32), 86, 8),
          const SizedBox(height: 7),
          _bar(ink.withValues(alpha: filled ? 0.40 : 0.22), 58, 8),
          const SizedBox(height: 14),
          _bar(ink.withValues(alpha: 0.18), 86, 3),
          const SizedBox(height: 6),
          _bar(ink.withValues(alpha: 0.18), 76, 3),
          const SizedBox(height: 6),
          _bar(ink.withValues(alpha: 0.18), 50, 3),
          const Spacer(),
          Row(
            children: <Widget>[
              _bar(ink.withValues(alpha: 0.26), 28, 3),
              const Spacer(),
              Container(
                width: 13,
                height: 13,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: ink.withValues(alpha: 0.32)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────── 骨架屏 ───────────────────────────

/// 加载中的骨架：4 张与真实卡片同构的占位卡，整区做柔和呼吸（非转圈）。
///
/// 呼吸 1150ms 往返；系统减弱动画时定格在中位、不启动 ticker。
class PlazaSkeletonList extends StatefulWidget {
  const PlazaSkeletonList({super.key});

  @override
  State<PlazaSkeletonList> createState() => _PlazaSkeletonListState();
}

class _PlazaSkeletonListState extends State<PlazaSkeletonList>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: PlazaDurations.skeletonBreath,
  );

  bool _reduceMotion = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool reduce =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduce == _reduceMotion && (_reduceMotion || _controller.isAnimating)) {
      return;
    }
    _reduceMotion = reduce;
    if (reduce) {
      _controller
        ..stop()
        ..value = 0.5;
    } else {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Semantics(
      container: true,
      label: '正在加载清单',
      liveRegion: true,
      child: ExcludeSemantics(
        child: FadeTransition(
          opacity: Tween<double>(begin: 0.56, end: 1.0).animate(
            CurvedAnimation(parent: _controller, curve: Curves.easeInOut),
          ),
          child: ListView.builder(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            itemCount: 4,
            itemBuilder: (BuildContext context, int index) => Padding(
              padding: const EdgeInsets.only(bottom: PlazaSpace.md),
              child: _SkeletonCard(color: cs.surfaceContainerHigh),
            ),
          ),
        ),
      ),
    );
  }
}

class _SkeletonCard extends StatelessWidget {
  const _SkeletonCard({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey<String>('plaza-skeleton-card'),
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.card),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // 书堆占位：三张错落的迷你纸卡。
              SizedBox(
                width: 88,
                height: 108,
                child: Stack(
                  children: <Widget>[
                    Positioned(
                      left: 24,
                      top: 0,
                      child: Transform.rotate(
                        angle: 0.10,
                        child: _Block(
                          width: 60,
                          height: 80,
                          color: color,
                          radius: 8,
                        ),
                      ),
                    ),
                    Positioned(
                      left: 12,
                      top: 7,
                      child: Transform.rotate(
                        angle: 0.045,
                        child: _Block(
                          width: 63,
                          height: 84,
                          color: color,
                          radius: 8,
                        ),
                      ),
                    ),
                    Positioned(
                      left: 0,
                      top: 15,
                      child: _Block(
                        width: 68,
                        height: 90,
                        color: color,
                        radius: 8,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    _Block(width: 64, height: 10, color: color),
                    const SizedBox(height: 10),
                    _Block(
                      width: double.infinity,
                      height: 16,
                      color: color,
                      radius: 6,
                    ),
                    const SizedBox(height: 7),
                    FractionallySizedBox(
                      widthFactor: 0.58,
                      child: _Block(
                        width: double.infinity,
                        height: 16,
                        color: color,
                        radius: 6,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: <Widget>[
                        _Block(width: 20, height: 20, color: color, radius: 999),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: _Block(width: 68, height: 10, color: color),
                          ),
                        ),
                        _Block(width: 48, height: 10, color: color),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: <Widget>[
                        _Block(width: 52, height: 22, color: color, radius: 999),
                        const SizedBox(width: 6),
                        _Block(width: 46, height: 22, color: color, radius: 999),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Divider(color: cs.outlineVariant, height: 1),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              children: <Widget>[
                _Block(width: 74, height: 32, color: color, radius: 999),
                const Spacer(),
                _Block(width: 98, height: 12, color: color),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Block extends StatelessWidget {
  const _Block({
    required this.width,
    required this.height,
    required this.color,
    this.radius = 4,
  });

  final double width;
  final double height;
  final Color color;
  final double radius;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(radius),
      ),
    );
  }
}

// ─────────────────────────── 空态 / 错误态 ───────────────────────────

class PlazaEmptyView extends StatelessWidget {
  const PlazaEmptyView({
    super.key,
    required this.shelf,
    required this.onCreateList,
    required this.onOpenFavorites,
  });

  final ShareShelf shelf;
  final VoidCallback onCreateList;
  final VoidCallback onOpenFavorites;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool mature = shelf == ShareShelf.r18;
    return _CenteredScrollArea(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 320),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            const PaperStatusIllustration(kind: PaperArtKind.empty),
            const SizedBox(height: PlazaSpace.xl),
            Text(
              mature ? '这一档还空着' : '广场还空着',
              textAlign: TextAlign.center,
              style: PlazaType.screenTitle(context),
            ),
            const SizedBox(height: PlazaSpace.sm),
            Text(
              mature
                  ? '等一份只在夜里出现的清单。你可以先做第一个整理的人。'
                  : '有人把收藏理成清单，分享出来。第一份清单，也许就从你开始。',
              textAlign: TextAlign.center,
              style: PlazaType.body(context, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: PlazaSpace.xl),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: onCreateList,
                icon: const Icon(Icons.add_rounded, size: 20),
                label: const Text('新建清单'),
              ),
            ),
            const SizedBox(height: PlazaSpace.xs),
            TextButton(
              onPressed: onOpenFavorites,
              child: const Text('去我的收藏看看'),
            ),
          ],
        ),
      ),
    );
  }
}

class PlazaErrorView extends StatelessWidget {
  const PlazaErrorView({
    super.key,
    required this.onRetry,
    required this.onViewOffline,
  });

  final VoidCallback onRetry;
  final VoidCallback onViewOffline;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return _CenteredScrollArea(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 320),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            const PaperStatusIllustration(kind: PaperArtKind.error),
            const SizedBox(height: PlazaSpace.xl),
            Text(
              '清单没能铺开',
              textAlign: TextAlign.center,
              style: PlazaType.screenTitle(context),
            ),
            const SizedBox(height: PlazaSpace.sm),
            Text(
              '网络好像走神了，稍等一下再试。上次保存的清单还在，可以先离线翻翻。',
              textAlign: TextAlign.center,
              style: PlazaType.body(context, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: PlazaSpace.xl),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh_rounded, size: 20),
                label: const Text('再试一次'),
              ),
            ),
            const SizedBox(height: PlazaSpace.xs),
            TextButton(
              onPressed: onViewOffline,
              child: const Text('先看看离线缓存'),
            ),
          ],
        ),
      ),
    );
  }
}

class _CenteredScrollArea extends StatelessWidget {
  const _CenteredScrollArea({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        const EdgeInsets padding = EdgeInsets.fromLTRB(24, 8, 24, 24);
        final double minHeight = math.max(
          0,
          (constraints.hasBoundedHeight ? constraints.maxHeight : 0) -
              padding.vertical,
        );
        return SingleChildScrollView(
          padding: padding,
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: minHeight),
            child: Center(child: child),
          ),
        );
      },
    );
  }
}

// ─────────────────────────── 离线缓存提示 ───────────────────────────

/// 离线缓存条：固定在列表上方，高 48；右侧 IconButton 重新加载（tooltip）。
class OfflineBanner extends StatelessWidget {
  const OfflineBanner({super.key, required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
      child: Container(
        height: 48,
        padding: const EdgeInsets.only(left: 12, right: 2),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(PlazaRadius.field),
          border: Border.all(
            color: cs.outlineVariant.withValues(alpha: 0.85),
          ),
        ),
        child: Row(
          children: <Widget>[
            Icon(
              Icons.cloud_off_outlined,
              size: 18,
              color: cs.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '离线缓存 · 上次保存的清单',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PlazaType.meta(
                  context,
                  color: cs.onSurface,
                  fontWeight: FontWeight.w500,
                ).copyWith(fontSize: 12.5),
              ),
            ),
            IconButton(
              onPressed: onRetry,
              tooltip: '重新加载',
              icon: const Icon(Icons.refresh_rounded, size: 20),
              color: cs.primary,
              constraints: const BoxConstraints.tightFor(width: 48, height: 48),
              padding: EdgeInsets.zero,
            ),
          ],
        ),
      ),
    );
  }
}
