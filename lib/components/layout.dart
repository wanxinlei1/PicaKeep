import 'dart:math' as math;
import 'package:flutter/rendering.dart';
import '../base.dart';

class SliverGridDelegateWithComics extends SliverGridDelegate {
  SliverGridDelegateWithComics([
    this.useBriefMode = false,
    this.scale,
    String? layoutSetting,
    this.extraHeight = 0,
  ])  : layoutSetting = layoutSetting ?? appdata.settings[44],
        resolvedUseBriefMode =
            _resolveUseBriefMode(useBriefMode, layoutSetting ?? appdata.settings[44]),
        resolvedScale =
            _resolveScale(scale, layoutSetting ?? appdata.settings[44]);

  final bool useBriefMode;
  final String? scale;
  final String layoutSetting;
  final bool resolvedUseBriefMode;
  final double resolvedScale;

  /// 详细模式卡片在基准高度（164 * scale）之上追加的高度。
  ///
  /// 用途：本地收藏的「标签显示行数」设为 3 时，定高卡片放不下"3 行标签 + id 行
  /// + 日期行"，需要把列表的行高一起抬上去（网格是定高的，卡片自己长不高）。
  final double extraHeight;

  /// 只按"额外高度"构造（其余参数沿用默认/设置）。
  ///
  /// 位置参数版本的第三、四项都是可选的，直接写 `SliverGridDelegateWithComics(
  /// null, null, null, extra)` 可读性太差，这里给个命名构造。
  SliverGridDelegateWithComics.withExtraHeight(this.extraHeight)
      : useBriefMode = false,
        scale = null,
        layoutSetting = appdata.settings[44],
        resolvedUseBriefMode =
            _resolveUseBriefMode(false, appdata.settings[44]),
        resolvedScale = _resolveScale(null, appdata.settings[44]);

  static List<String> _splitLayoutSetting(String setting) {
    final parts = setting.split(',');
    if (parts.length == 1) {
      parts.add('1.0');
    }
    return parts;
  }

  static bool _resolveUseBriefMode(bool useBriefMode, String layoutSetting) {
    final setting = _splitLayoutSetting(layoutSetting);
    return useBriefMode || setting[0] == '1' || setting[0] == '2';
  }

  static double _resolveScale(String? scale, String layoutSetting) {
    final setting = _splitLayoutSetting(layoutSetting);
    return double.tryParse(scale ?? setting[1]) ?? 1.0;
  }

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) =>
      _buildLayout(constraints, resolvedUseBriefMode, resolvedScale);

  /// 按 sliver 交叉轴可用宽度解析网格度量（53 号计划 §7 D1/D3）。
  ///
  /// 页面做「按索引精确算行偏移」的定位时（点击通知跳转到网格条目）必须与
  /// 真实 delegate 使用同一套算式，否则列数或行高差一档会让滚动位置漂移。
  /// [getLayout] 与本方法共用同一实现，避免两处公式各写一份后悄悄分叉。
  ///
  /// 注意：调用方传的应是 **GridView 内部 sliver 的 crossAxisExtent**，即
  /// 页面 `LayoutBuilder` 的 `constraints.maxWidth` 减去 GridView 左右 padding
  /// （本页为 4+4）。
  ({int crossAxisCount, double mainAxisStride, double childMainAxisExtent})
      resolveMetrics(double crossAxisExtent) =>
          _resolveMetrics(crossAxisExtent, resolvedUseBriefMode, resolvedScale);

  /// 兼容入口：旧调用方按「详细档 + 指定 scale」取 layout。
  SliverGridLayout getDetailedModeLayout(
          SliverConstraints constraints, double scale) =>
      _buildLayout(constraints, false, scale);

  /// 兼容入口：旧调用方按「简略档 + 指定 scale」取 layout。
  SliverGridLayout getBriefModeLayout(
          SliverConstraints constraints, double scale) =>
      _buildLayout(constraints, true, scale);

  SliverGridLayout _buildLayout(
    SliverConstraints constraints,
    bool brief,
    double scale,
  ) {
    final metrics = _resolveMetrics(
      constraints.crossAxisExtent,
      brief,
      scale,
    );
    return SliverGridRegularTileLayout(
      crossAxisCount: metrics.crossAxisCount,
      mainAxisStride: metrics.mainAxisStride,
      // 简略档的 crossAxisSpacing 恒为 0，两种档位都可按「总宽 / 列数」计算。
      crossAxisStride: constraints.crossAxisExtent / metrics.crossAxisCount,
      childMainAxisExtent: metrics.childMainAxisExtent,
      childCrossAxisExtent:
          constraints.crossAxisExtent / metrics.crossAxisCount,
      reverseCrossAxis: brief
          ? axisDirectionIsReversed(constraints.crossAxisDirection)
          : false,
    );
  }

  ({int crossAxisCount, double mainAxisStride, double childMainAxisExtent})
      _resolveMetrics(double crossAxisExtent, bool brief, double scale) {
    if (brief) {
      final maxCrossAxisExtent = 192.0 * scale;
      const crossAxisSpacing = 0.0;
      final count = math.max(
        1,
        (crossAxisExtent / (maxCrossAxisExtent + crossAxisSpacing)).ceil(),
      );
      final usableCrossAxisExtent = math.max(
        0.0,
        crossAxisExtent - crossAxisSpacing * (count - 1),
      );
      final childCrossAxisExtent = usableCrossAxisExtent / count;
      final childMainAxisExtent = childCrossAxisExtent / 0.72;
      return (
        crossAxisCount: count,
        mainAxisStride: childMainAxisExtent,
        childMainAxisExtent: childMainAxisExtent,
      );
    }
    const maxCrossAxisExtent = 650.0;
    final count = math.max(
      1,
      (crossAxisExtent / maxCrossAxisExtent).ceil(),
    );
    final itemHeight = 164 * scale + extraHeight;
    return (
      crossAxisCount: count,
      mainAxisStride: itemHeight,
      childMainAxisExtent: itemHeight,
    );
  }

  @override
  bool shouldRelayout(covariant SliverGridDelegate oldDelegate) {
    return oldDelegate is! SliverGridDelegateWithComics ||
        oldDelegate.resolvedUseBriefMode != resolvedUseBriefMode ||
        oldDelegate.resolvedScale != resolvedScale ||
        // extraHeight 必须参与比较：否则改了「标签行数」回到列表时不会重排行高。
        oldDelegate.extraHeight != extraHeight;
  }
}