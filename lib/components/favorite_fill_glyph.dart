import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 041 · 收藏填充色。轻提示与详情页「收藏」按钮共用这一处，
/// 避免两处各写一份 hex；后续做"可自定义收藏色"时只改这里。
const favoriteFillColor = Color(0xFFFF3B5C);

/// 042 · 本地收藏的实心色（珊瑚橙，用户从 10 个橙谱系候选里选定）。
/// 与在线收藏的玫红成对出现，让两种收藏一眼可分。
const localFavoriteFillColor = Color(0xFFFF7043);

/// 043 · 收藏填充动效时长，轻提示与详情页按钮共用这一处。
///
/// 用户在真机看过 160ms 版后反馈"太快"，先调到 200ms；又在动效实验室里试过
/// 200–3000ms 的滑条后定为 **380ms**。`favoriteFillMotion` 的分段是按 0..1
/// 归一化的，所以只改时长、曲线与各段比例自动等比拉长。
/// 轻提示里这条进度同时驱动胶囊的完成脉冲（1.05 峰值），两者必须同源，
/// 否则图标和胶囊会各走各的节奏。
const favoriteFillDuration = Duration(milliseconds: 380);

/// 041 · D 方案：把 0..1 的完成进度映射为三组视觉量。
///
/// - `fill`：实心书签的覆盖度（0 = 空心，1 = 实心）；
/// - `iconScale`：图标缩放（先缩到 0.7，再弹到 1.15，最后回落到 1）；
/// - `ring`：圆环进度；`< 0` 表示不画圆环。
///
/// 参数与 `icon_motion_lab_page.dart` 的 D 变体逐字一致，改之前先看实验室。
({double fill, double iconScale, double ring}) favoriteFillMotion(double t) {
  // 端点短路：动画末帧常是 0.9999999999999999，若不短路会让"末态 32dp"
  // 这类断言和实际渲染停在 31.999…，也给测试引入 1e-16 级噪声。
  if (t <= 0) return (fill: 0, iconScale: 1, ring: -1);
  if (t >= 1) return (fill: 1, iconScale: 1, ring: 1);
  const shrinkEnd = .3;
  if (t < shrinkEnd) {
    return (fill: 0, iconScale: 1 - .3 * (t / shrinkEnd), ring: -1);
  }
  final u = (t - shrinkEnd) / (1 - shrinkEnd);
  final iconScale = u < .6 ? .7 + .45 * (u / .6) : 1.15 - .15 * ((u - .6) / .4);
  return (fill: u, iconScale: iconScale, ring: u);
}

/// 041 · 收藏图标：空心/实心双图标交叉 + 过冲缩放 + 扩散圆环。
///
/// 只负责"给定进度怎么画"，不持有动画控制器——轻提示用自己的
/// `_completion`（160ms）驱动，详情页按钮用自己的控制器驱动，
/// 两边共享同一套视觉参数。
class FavoriteFillGlyph extends StatelessWidget {
  const FavoriteFillGlyph({
    super.key,
    required this.motion,
    required this.emptyIcon,
    required this.filledIcon,
    required this.size,
    required this.color,
    this.fillColor = favoriteFillColor,
  });

  final ({double fill, double iconScale, double ring}) motion;
  final IconData emptyIcon;
  final IconData filledIcon;
  final double size;

  /// 空心态颜色（跟随文字 / 主题）。
  final Color color;
  final Color fillColor;

  @override
  Widget build(BuildContext context) {
    final ring = motion.ring;
    // 圆环最大 32dp，必须允许溢出：Stack 默认 Clip.hardEdge 会把圆环裁到
    // 盒子尺寸。Clip.none 让 20dp 的布局盒也能完整画出 32dp 圆环——
    // 布局宽度因此保持原样，不需要像实验室那样把图标盒撑到 30dp。
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        alignment: Alignment.center,
        clipBehavior: Clip.none,
        children: [
          if (ring >= 0)
            OverflowBox(
              maxWidth: 36,
              maxHeight: 36,
              child: Container(
                width: 8 + 24 * ring,
                height: 8 + 24 * ring,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: fillColor.withValues(
                      alpha: (0.9 *
                              math.pow((1 - ring).clamp(0.0, 1.0), 0.6))
                          .clamp(0.0, 1.0)
                          .toDouble(),
                    ),
                    width: 2.5,
                  ),
                ),
              ),
            ),
          Transform.scale(
            scale: motion.iconScale,
            child: SizedBox(
              width: size,
              height: size,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Opacity(
                    opacity: (1 - motion.fill).clamp(0.0, 1.0),
                    child: Icon(emptyIcon, size: size, color: color),
                  ),
                  Opacity(
                    opacity: motion.fill.clamp(0.0, 1.0),
                    child: Icon(filledIcon, size: size, color: fillColor),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
