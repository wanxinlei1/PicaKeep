import 'package:flutter/material.dart';

/// 065 · 多选选中框的**统一组件**（收藏夹 / 已下载 / 下载管理器三页同款）。
///
/// 参数口径来自 `docs/UI设计规范-选中框与进度条.md` §1：
/// - 框外 margin 竖 2 / 横 4（不是框与卡片之间的内缝）；
/// - 框**贴卡片外沿**，圆角与卡片同心（卡片 16 → 框 16，收藏夹卡片 12 → 框 12）；
/// - 描边 `Border.all(primary@.75, width: 1.2)`，填充 `primary@.14`；
/// - 无渐变、无阴影、无负 inset。
///
/// ## 为什么是 `Padding → TweenAnimationBuilder → DecoratedBox`
///
/// **不能用**带 `decoration` 的 `Container` / `AnimatedContainer`：
/// `BoxDecoration.padding` 等于 `border.dimensions`（Flutter SDK
/// `box_decoration.dart`），而 `Container._paddingIncludingDecoration` 会把这份
/// padding 叠加到自己的 `padding` 上 —— 于是"只是换了个颜色"的选中态会**真的**
/// 把子组件挤窄 1.2/边（已下载卡片 160 → 157.6、管理器 114 → 116.4 抖动）。
/// `DecoratedBox` 不参与布局，只画背景，子组件 Rect 与装饰层 Rect 恒等。
///
/// ## `frameKey` 常驻
///
/// [frameKey] 挂在**内层 `DecoratedBox`**（不含 margin，因此与卡片 Rect 相等），
/// 且**未选中时也在树里**（只把颜色置透明）。因此几何断言在各状态下都稳定；
/// 任何"未选中就没有选中层"（`findsNothing`）的断言都是语义错的 —— 判断是否
/// 选中请读装饰颜色/描边透明度，不要看 Key 在不在。
///
/// 根 [key] 挂在 `Padding` 上，**不用于几何断言**（含 margin，Rect 会比卡片大
/// 8 横 / 4 竖）。
class ComicSelectionFrame extends StatelessWidget {
  const ComicSelectionFrame({
    super.key,
    this.frameKey,
    required this.selected,
    required this.child,
    this.radius = kComicSelectionFrameRadius,
    this.margin = kComicSelectionFrameMargin,
    this.duration = kComicSelectionFrameDuration,
  });

  /// 挂在内层 `DecoratedBox` 上的锚点（常驻，不随选中状态增删）。
  final Key? frameKey;

  final bool selected;
  final Widget child;

  /// 与卡片外轮廓同心的圆角（已下载 / 管理器 16，收藏夹 12）。
  final double radius;

  /// 框**外**的间距；与卡片无关，不改卡片尺寸。
  final EdgeInsetsGeometry margin;

  final Duration duration;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    // 系统「减弱动画」打开时不做 160ms 过渡（直接切到终态）。
    final animationsDisabled =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final effectiveDuration = animationsDisabled ? Duration.zero : duration;

    return Padding(
      padding: margin,
      child: TweenAnimationBuilder<Decoration>(
        tween: DecorationTween(
          begin: kComicSelectionFrameIdleDecoration(radius),
          end: selected
              ? comicSelectionFrameSelectedDecoration(
                  colorScheme.primary, radius)
              : kComicSelectionFrameIdleDecoration(radius),
        ),
        duration: effectiveDuration,
        // 只 lerp 颜色：描边宽度/圆角在两种状态里**完全一致**（1.2 / radius），
        // 避免 `border: null → 非 null` 的 tween 失败与布局跳变。
        builder: (context, decoration, child) => DecoratedBox(
          key: frameKey,
          decoration: decoration,
          child: child,
        ),
        child: child,
      ),
    );
  }
}

/// 选中态装饰：几何与 [kComicSelectionFrameIdleDecoration] **完全相同**，
/// 只把颜色由透明打开（1.2 @ primary 75% + primary 14% 填充）。
///
/// 公开给「不参与布局的覆盖层」复用（`BatchDownloadSelectionMarker`）：
/// 在线收藏 / 探索 / 在线搜索的选中框与已下载页共用同一套描边规格，
/// 避免两处各写一份颜色/宽度常量后悄悄漂移。
BoxDecoration comicSelectionFrameSelectedDecoration(
  Color primary,
  double radius,
) {
  return BoxDecoration(
    color: primary.withValues(alpha: kComicSelectionFrameFillAlpha),
    border: Border.all(
      color: primary.withValues(alpha: kComicSelectionFrameBorderAlpha),
      width: kComicSelectionFrameBorderWidth,
    ),
    borderRadius: BorderRadius.circular(radius),
  );
}

/// 未选中态装饰：**几何与选中态完全相同**，只把颜色置透明。
///
/// 这样 `frameKey` 的 `DecoratedBox` 常驻、`border.dimensions` 常驻，
/// 选中/取消都不会改变任何布局量。
BoxDecoration kComicSelectionFrameIdleDecoration(double radius) {
  return BoxDecoration(
    color: Colors.transparent,
    border: Border.all(
      color: Colors.transparent,
      width: kComicSelectionFrameBorderWidth,
    ),
    borderRadius: BorderRadius.circular(radius),
  );
}

/// 已下载 / 下载管理器卡片的圆角（与 `ClipRRect` 一致）。
const double kComicSelectionFrameRadius = 16;

/// 框**外**的默认间距：竖 2 / 横 4（相邻两框/两卡都相距 4）。
const EdgeInsets kComicSelectionFrameMargin =
    EdgeInsets.symmetric(vertical: 2, horizontal: 4);

/// 选中过渡时长（收藏夹/已下载/管理器同款）。
const Duration kComicSelectionFrameDuration = Duration(milliseconds: 160);

const double kComicSelectionFrameBorderWidth = 1.2;
const double kComicSelectionFrameBorderAlpha = 0.75;
const double kComicSelectionFrameFillAlpha = 0.14;
