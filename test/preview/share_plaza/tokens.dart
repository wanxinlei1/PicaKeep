/// 分享清单广场 · 设计变量、文本语义与主题。
///
/// 颜色全部来自 [ColorScheme] 语义角色（`surface*` / `primary*` /
/// `secondary*` / `tertiary*` / `outline*` / `error*`），不写字面色值；
/// 字号与字重一律在主题 [TextTheme] 上 `copyWith`，保住字体回退链。
/// 主题来源与项目一致：`ColorScheme.fromSeed(seedColor: Colors.purple)` +
/// `useMaterial3: true`（见 `lib/main.dart` 的 `MaterialApp.theme`）。
library;

import 'package:flutter/material.dart';

/// 4 的倍数间距，沿用项目节奏。
abstract final class PlazaSpace {
  static const double xxs = 2;
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 20;
  static const double xxl = 24;
  static const double xxxl = 32;
}

/// 圆角阶梯：8 缩略图 / 10 行 / 11 分段外 / 8 分段内 / 12 输入与主按钮 /
/// 18 清单卡 / 24 底部浮层 / 999 胶囊。
abstract final class PlazaRadius {
  static const double thumbnail = 8;
  static const double row = 10;
  static const double segmentOuter = 11;
  static const double segmentInner = 8;
  static const double field = 12;
  static const double card = 18;
  static const double sheet = 24;
  static const double pill = 999;
}

/// 动效时长。条目展开 240ms 落在 200–300ms 的要求内；侧栏跟手 220ms
/// 与 AI 会话侧栏一致。
abstract final class PlazaDurations {
  static const Duration cardExpand = Duration(milliseconds: 240);
  static const Duration drawerSlide = Duration(milliseconds: 220);
  static const Duration segmentSpringSettle = Duration(milliseconds: 420);
  static const Duration skeletonBreath = Duration(milliseconds: 1150);
  static const Duration pageTransition = Duration(milliseconds: 220);
}

/// 最小可点区（Android 48dp，iOS 44dp 也自然满足）。
const double plazaMinTapTarget = 48;

/// 宽画幅兜底：预览窗口被拉宽时，内容仍按手机单列居中，不横向拉满。
const double plazaContentMaxWidth = 480;

/// 文本语义。全部基于主题 TextTheme，不直接构造裸 TextStyle。
abstract final class PlazaType {
  static TextStyle _base(BuildContext context, TextStyle? style) =>
      style ??
      Theme.of(context).textTheme.bodyMedium ??
      DefaultTextStyle.of(context).style;

  /// 广场 / 详情顶栏的页面标题（项目顶栏标题 18，这里 19 稍作强调）。
  static TextStyle pageTitle(BuildContext context) => _base(
        context,
        Theme.of(context).textTheme.titleLarge,
      ).copyWith(
        fontSize: 19,
        fontWeight: FontWeight.w700,
        height: 1.25,
        letterSpacing: 0.3,
      );

  /// 详情 / 占位页顶栏标题。
  static TextStyle screenTitle(BuildContext context) => _base(
        context,
        Theme.of(context).textTheme.titleLarge,
      ).copyWith(
        fontSize: 20,
        fontWeight: FontWeight.w700,
        height: 1.3,
      );

  /// 详情页的清单大标题。
  static TextStyle heroTitle(BuildContext context) => _base(
        context,
        Theme.of(context).textTheme.headlineSmall,
      ).copyWith(
        fontSize: 22,
        fontWeight: FontWeight.w700,
        height: 1.34,
        letterSpacing: 0.1,
      );

  /// 清单卡片标题（最多 2 行）。
  static TextStyle cardTitle(BuildContext context) => _base(
        context,
        Theme.of(context).textTheme.titleMedium,
      ).copyWith(
        fontSize: 17,
        fontWeight: FontWeight.w700,
        height: 1.36,
        letterSpacing: 0.1,
      );

  /// 区块小标题（详情条目区、预览控制分组等）。
  static TextStyle sectionTitle(BuildContext context) => _base(
        context,
        Theme.of(context).textTheme.titleMedium,
      ).copyWith(
        fontSize: 16,
        fontWeight: FontWeight.w700,
        height: 1.3,
      );

  /// 展开内页 / 详情里的条目名。
  static TextStyle itemTitle(BuildContext context) => _base(
        context,
        Theme.of(context).textTheme.titleSmall,
      ).copyWith(
        fontSize: 14.5,
        fontWeight: FontWeight.w600,
        height: 1.4,
      );

  /// 正文（简介、空态说明）。
  static TextStyle body(BuildContext context, {Color? color}) => _base(
        context,
        Theme.of(context).textTheme.bodyMedium,
      ).copyWith(
        fontSize: 14.5,
        fontWeight: FontWeight.w400,
        height: 1.65,
        color: color ?? Theme.of(context).colorScheme.onSurface,
      );

  /// 次级正文。
  static TextStyle bodySmall(BuildContext context, {Color? color}) => _base(
        context,
        Theme.of(context).textTheme.bodySmall,
      ).copyWith(
        fontSize: 12.5,
        fontWeight: FontWeight.w400,
        height: 1.5,
        color: color ?? Theme.of(context).colorScheme.onSurfaceVariant,
      );

  /// 元信息（更新时间、条目数、来源）。
  static TextStyle meta(
    BuildContext context, {
    Color? color,
    FontWeight? fontWeight,
  }) =>
      _base(context, Theme.of(context).textTheme.labelMedium).copyWith(
        fontSize: 11.5,
        fontWeight: fontWeight ?? FontWeight.w500,
        height: 1.35,
        letterSpacing: 0.1,
        color: color ?? Theme.of(context).colorScheme.onSurfaceVariant,
      );

  /// 自定义标签。
  static TextStyle tag(BuildContext context, {Color? color}) => _base(
        context,
        Theme.of(context).textTheme.labelMedium,
      ).copyWith(
        fontSize: 11.5,
        fontWeight: FontWeight.w500,
        height: 1.25,
        color: color ?? Theme.of(context).colorScheme.onSurfaceVariant,
      );

  /// 档位徽标。
  static TextStyle badge(BuildContext context, {Color? color}) => _base(
        context,
        Theme.of(context).textTheme.labelSmall,
      ).copyWith(
        fontSize: 11,
        fontWeight: FontWeight.w600,
        height: 1.2,
        letterSpacing: 0.2,
        color: color,
      );

  /// 索引眉题（「清单 · 6 条」、分组标题）。
  static TextStyle eyebrow(BuildContext context, {Color? color}) => _base(
        context,
        Theme.of(context).textTheme.labelMedium,
      ).copyWith(
        fontSize: 11,
        fontWeight: FontWeight.w700,
        height: 1.25,
        letterSpacing: 0.8,
        color: color ?? Theme.of(context).colorScheme.primary,
      );

  /// 卡片 / 页面里的文字动作（展开、查看全部）。
  static TextStyle action(BuildContext context, {Color? color}) => _base(
        context,
        Theme.of(context).textTheme.labelLarge,
      ).copyWith(
        fontSize: 13,
        fontWeight: FontWeight.w600,
        height: 1.25,
        letterSpacing: 0.1,
        color: color,
      );
}

/// 一档分段的完整色板：轨道底 / 轨道描边 / 滑块 / 滑块投影 / 未选文字 / 选中文字。
///
/// 默认分段不传 `tone`，由 [PlazaSegmentedTabs] 回落到主题色；只有
/// 「全年龄 / R18」档位控件（广场顶栏 + 编辑器内容分级）传 [PlazaTierColors]。
@immutable
class PlazaToneColors {
  const PlazaToneColors({
    required this.trackColor,
    required this.borderColor,
    required this.thumbColor,
    required this.thumbShadowColor,
    required this.inactiveForegroundColor,
    required this.selectedForegroundColor,
  });

  /// 整条轨道底色。
  final Color trackColor;

  /// 轨道 1px 描边色。
  final Color borderColor;

  /// 选中滑块底色。
  final Color thumbColor;

  /// 滑块投影色（含 alpha；alpha 为 0 时按无投影处理）。
  final Color thumbShadowColor;

  /// 未选档文字色（用“当前档位色板”的 inactive 色）。
  final Color inactiveForegroundColor;

  /// 选中档文字色（全年龄 #215A5A、R18 白色）。
  final Color selectedForegroundColor;
}

/// 「全年龄 / R18」两档专用完整色板（用户指定色号，2026-12-30 修订；
/// 全年龄为湖水青，R18 为玫瑰粉）。仅用于这两个档位的分段控件（广场顶栏 +
/// 编辑器「内容分级」；其它分段不传、保持主题紫白）：
///
/// * 全年龄 · 湖水青：轨道 `#EDFAFA`、描边 `#B7E4E4`、滑块 `#3BC4C4`、
///   滑块投影 `rgba(59,196,196,.35)`、未选文字 `#215A5A`、选中文字 `#215A5A`
///   （2026-12-31 用户指定，原白色）；
/// * R18 · 玫瑰粉：轨道 `#FFF2F6`、描边 `#F8C8DA`、滑块 `#EC6E9B`、
///   滑块投影 `rgba(236,110,155,.35)`、未选文字 `#6B2C46`、选中文字 `#FFFFFF`。
///
/// 用户给的是固定色号：浅色 / 深色主题都直接用同一套（深色下不做反相 /
/// 自适应），保持湖水青 / 玫瑰粉。分段控件切换时所有颜色随滑块位置在
/// 两档色板间插值，轨道底 / 描边 / 未选文字 / 投影都平滑过渡。
///
/// ⚠ 无障碍注记：用户指定全年龄选中文字 `#215A5A`、R18 选中文字 `#FFFFFF`。
/// 实测 `#215A5A` on `#3BC4C4` 约 3.69:1、白字 on `#EC6E9B` 约 2.89:1（均低于
/// 4.5:1；全年龄由原白字约 2.13:1 提高）；按用户指定实现，待产品决策。
/// 未选文字对轨道实测：湖水青 `#215A5A` on `#EDFAFA` 约 7.35:1、玫瑰粉
/// `#6B2C46` on `#FFF2F6` 约 9.30:1，均达标。
@immutable
class PlazaTierColors {
  const PlazaTierColors({required this.allAges, required this.r18});

  /// 全年龄 · 湖水青。
  final PlazaToneColors allAges;

  /// R18 · 玫瑰粉。
  final PlazaToneColors r18;

  // ── 用户指定色号（固定，不随主题 brightness 变化）────────────────────
  static const Color lakeTrack = Color(0xFFEDFAFA);
  static const Color lakeBorder = Color(0xFFB7E4E4);
  static const Color lakeThumb = Color(0xFF3BC4C4);

  /// rgba(59, 196, 196, .35)：0.35 × 255 = 89.25 → 0x59。
  static const Color lakeShadowColor = Color(0x593BC4C4);
  static const Color lakeInactive = Color(0xFF215A5A);

  /// 全年龄选中档文字色（用户指定 #215A5A，2026-12-31 修订；原白色）。
  static const Color lakeSelected = Color(0xFF215A5A);

  static const Color roseTrack = Color(0xFFFFF2F6);
  static const Color roseBorder = Color(0xFFF8C8DA);
  static const Color roseThumb = Color(0xFFEC6E9B);

  /// rgba(236, 110, 155, .35)：0.35 × 255 = 89.25 → 0x59。
  static const Color roseShadowColor = Color(0x59EC6E9B);
  static const Color roseInactive = Color(0xFF6B2C46);

  static const Color selectedWhite = Color(0xFFFFFFFF);

  static const PlazaTierColors palette = PlazaTierColors(
    allAges: PlazaToneColors(
      trackColor: lakeTrack,
      borderColor: lakeBorder,
      thumbColor: lakeThumb,
      thumbShadowColor: lakeShadowColor,
      inactiveForegroundColor: lakeInactive,
      selectedForegroundColor: lakeSelected,
    ),
    r18: PlazaToneColors(
      trackColor: roseTrack,
      borderColor: roseBorder,
      thumbColor: roseThumb,
      thumbShadowColor: roseShadowColor,
      inactiveForegroundColor: roseInactive,
      selectedForegroundColor: selectedWhite,
    ),
  );

  /// 固定色板：浅色 / 深色主题相同（用户指定色号，不随 brightness 改）。
  static PlazaTierColors of(BuildContext context) => palette;

  // 向后兼容（task-10 的调用 / QA 旧断言）：语义 = 滑块底色 / 选中文字色。
  Color get allAgesSelected => allAges.thumbColor;
  Color get allAgesForeground => allAges.selectedForegroundColor;
  Color get r18Selected => r18.thumbColor;
  Color get r18Foreground => r18.selectedForegroundColor;
}

/// 与项目一致的种子色策略 + M3；只统一了按钮/浮层的最小尺寸与形状。
///
/// 不设 `fontFamily`：项目无自定义字体，沿用主题默认字体回退链。
ThemeData buildSharePlazaTheme(Brightness brightness) {
  final ColorScheme scheme = ColorScheme.fromSeed(
    seedColor: Colors.purple,
    brightness: brightness,
  );
  final ThemeData base = ThemeData(colorScheme: scheme, useMaterial3: true);
  final TextTheme text = base.textTheme;
  final TextStyle labelStyle = (text.labelLarge ?? const TextStyle()).copyWith(
    fontWeight: FontWeight.w600,
    letterSpacing: 0.2,
  );
  final RoundedRectangleBorder buttonShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(PlazaRadius.field),
  );
  final RoundedRectangleBorder textButtonShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(PlazaRadius.row),
  );

  return base.copyWith(
    scaffoldBackgroundColor: scheme.surface,
    filledButtonTheme: FilledButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll<Size>(Size.fromHeight(48)),
        padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
          EdgeInsets.symmetric(horizontal: 18),
        ),
        shape: WidgetStatePropertyAll<OutlinedBorder>(buttonShape),
        textStyle: WidgetStatePropertyAll<TextStyle>(labelStyle),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll<Size>(Size.fromHeight(48)),
        padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
          EdgeInsets.symmetric(horizontal: 16),
        ),
        shape: WidgetStatePropertyAll<OutlinedBorder>(buttonShape),
        textStyle: WidgetStatePropertyAll<TextStyle>(labelStyle),
        side: WidgetStatePropertyAll<BorderSide>(
          BorderSide(color: scheme.outlineVariant),
        ),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll<Size>(Size(48, 48)),
        padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
          EdgeInsets.symmetric(horizontal: 12),
        ),
        shape: WidgetStatePropertyAll<OutlinedBorder>(textButtonShape),
        textStyle: WidgetStatePropertyAll<TextStyle>(labelStyle),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: scheme.inverseSurface,
      contentTextStyle: text.bodyMedium?.copyWith(
        color: scheme.onInverseSurface,
        fontSize: 13.5,
        height: 1.4,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(PlazaRadius.field),
      ),
      insetPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      elevation: 0,
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: scheme.surfaceContainerLow,
      modalBackgroundColor: scheme.surfaceContainerLow,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(PlazaRadius.sheet),
        ),
      ),
      clipBehavior: Clip.antiAlias,
    ),
    dividerTheme: DividerThemeData(
      color: scheme.outlineVariant,
      thickness: 1,
      space: 1,
    ),
  );
}
