/// 库视图「档位」选择器（36 号）：工具栏一颗按钮 → 圆角面板 → 平铺选项。
///
/// ## 为什么抽成共享组件
///
/// 用户要求「所有页的这个三档切换都改成和刚刚图集页的那个样式一样」。
/// 涉及多个页面（已下载 / 图片收藏 / 图库 / 回收站），各自复制一份样式必然分叉
/// —— 一旦分叉，用户下次就会看到"同一件事在几个地方长得不一样"。
///
/// ## 视觉来源：探索页的 `_EntryMenu`（用户点名的参考）
///
/// 数值**全部照抄** `pages/explore/explore_page.dart` 的 `_EntryMenu`：
/// - 面板：右上对齐的 `Dialog` + 圆角 18 + 宽 280（与图集页
///   「资源库显示设置」面板同款），底色固定 `colorScheme.surface`；
///   `Dialog` 在 M3 下默认是 `surfaceContainerHigh`（偏灰），与未选中行图标块的
///   `surfaceContainerHighest` 几乎同色，整块会糊成一片灰——必须显式指定；
/// - 标题行：12px / `onSurfaceVariant` / `w500`；
/// - 选项：`minHeight: 52` / `padding: h12 v8` / 圆角 12；选中 `secondaryContainer`
///   铺底；左侧 32×32 圆角 10 的图标块（选中 `surface@0.65` / 未选中
///   `surfaceContainerHighest`，图标 19）；尾部 20 宽位放 `check_circle_rounded`。
///
/// 图集页的档位区（`pages/local_library_page.dart` 的 `_buildTierSection`）也改用
/// 本文件的 [LibraryViewSelectorTile]，所以"同一套样式"是**一处实现**，
/// 不是两处长得像。
///
/// ## 为什么不做成 `PopupMenuButton`
///
/// 探索页那个是 `PopupMenuButton` + 自定义 `PopupMenuItem`，但它的选项**不需要**
/// 禁用态与禁用原因。而档位在"远程不可用"时必须**置灰 + 写明原因**而不是消失
/// （36 号真机反馈的教训：藏起来等于功能不存在）。选项用普通 `InkWell` 自行
/// 控制禁用渲染；默认放在 `Dialog`，有按钮锚点时放在弹出菜单路由中。
library;

import 'package:flutter/material.dart';

import 'package:picakeep/tools/translations.dart';

/// 面板默认宽度（与图集页「资源库显示设置」面板一致）。
///
/// 只有内容真有这么宽的页面才用它。档位 / 命令面板的内容明显更窄时，调用方不要
/// 改这个默认值（会波及其他页面），而是按内容实测宽度传 [showLibraryViewSelector]
/// 的 `panelWidth` / [LibraryViewSelectorAction] 的 `panelWidth`：算式见
/// [libraryViewSelectorPanelWidthForLabels]（短档位用
/// [libraryViewSelectorCompactPanelWidth]）。
const double libraryViewSelectorPanelMaxWidth = 280;

/// 单个选项的最小高度。
const double libraryViewSelectorTileMinHeight = 52;

/// 选项容器的圆角。
const double libraryViewSelectorTileRadius = 12;

/// 选项左侧图标块的边长（圆角为其 1/3 左右，照抄探索页的 32 / 10）。
const double libraryViewSelectorIconBoxSize = 32;

/// 图标块内图标的尺寸。
const double libraryViewSelectorIconSize = 19;

/// 面板顶端的留白：与图集页那个面板同款（避开 AppBar）。
const EdgeInsets libraryViewSelectorPanelInset =
    EdgeInsets.only(top: 72, right: 12, left: 80);

/// 面板整体高度的上限系数（乘屏幕高度）。超过就滚动，不 overflow。
const double libraryViewSelectorPanelMaxHeightFactor = 0.6;

/// 面板圆角（`showMenu` 路径、`Dialog` 路径与收藏页「更多操作」面板共用）。
const double libraryViewSelectorPanelRadius = 18;

/// 面板标题行的内边距（标题为 12px / `onSurfaceVariant` / `w500`）。
const EdgeInsets libraryViewSelectorPanelTitlePadding =
    EdgeInsets.fromLTRB(16, 12, 16, 8);

/// 面板标题字号。
const double libraryViewSelectorPanelTitleFontSize = 12;

/// 面板顶边与锚点按钮底边的间距（`showMenu` 路径与收藏页「更多操作」共用）。
const double libraryViewSelectorPanelAnchorGap = 4;

/// 面板的浮起高度：与 `showMenu` 弹出菜单的 `elevation: 3` 对齐。
///
/// `Dialog` 在 M3 下默认 `shadowColor: Colors.transparent`（等于没有阴影），
/// 同一套面板走 `Dialog` 时会比走 `showMenu` 平一大截；两条路径都给同一个
/// elevation 与 `colorScheme.shadow`，面板才真的像"浮在页面上的卡片"。
const double libraryViewSelectorPanelElevation = 3;

/// 紧凑面板（收藏页 / 图片收藏 / 回收站等只有「本地 / 远程（漫画 / 图集）」两字
/// 档位的页面）的宽度下限。
///
/// 选项行除标签外固定占 112dp：行外 `8×2` + 行内 `12×2` + 图标块 32 +
/// 图标/标签间距 12 + 标签/勾位间距 8 + 勾位 20。两字 14px 标签 28，再加标签
/// 呼吸 8，合计 148 只是"刚好不折行、不贴边"的硬底线；取 170 是让两字档位看起来
/// 像正常对话框而不是被挤扁的按钮，再窄就开始显得局促。
const double libraryViewSelectorPanelCompactMinWidth = 170;

/// 紧凑面板的宽度上限：内容再长（英文翻译、用户调大字号）也不超过它，
/// 避免又回到"两个词占掉大半屏"的老问题。
const double libraryViewSelectorPanelCompactMaxWidth = 200;

/// 选项行除标签外的固定占宽（dp）。
///
/// 与 [LibraryViewSelectorTile] 的真实结构一一对应：行外 `8×2` + 行内 `12×2`
/// + 图标块 32 + 图标/标签间距 12 + 标签/勾位间距 8 + 勾位 20 = 112。
/// 标签本身另算（按实际字号实测，见 [libraryViewSelectorPanelWidthForLabels]）。
const double _libraryViewSelectorTileFixedWidth = 112;

/// 标题行除标题文字外的固定占宽：标题左右内边距 `16×2`。
const double _libraryViewSelectorPanelTitleFixedWidth = 16 * 2;

/// 标签与勾位之间额外留出的呼吸（dp）。
///
/// 112 固定件里虽然含了 `8 + 20` 的勾位区，但那是勾位本身占掉的，不是文字自己的
/// 余量。`TextPainter` 量的是裸 `TextStyle` 的宽度，而真实渲染的 `Text` 会继承
/// 主题 `DefaultTextStyle`（M3 `bodyMedium` 带 `letterSpacing: 0.25`）——长标签
/// 会因此比测量值宽 1–2dp。留 8dp 后，任何字体 / 翻译下标签都不会因为这点差
/// 折行；顺序也正好对应「能放下标签 + 呼吸」。
const double _libraryViewSelectorLabelBreathing = 8;

/// 按内容实测面板宽度：取「标题行」与「最宽选项行」的较大值，再夹在
/// [minWidth] 与 [maxWidth] 之间。
///
/// 算式与 [LibraryViewSelectorTile] / `LibraryViewSelectorPanelBody` 的真实结构
/// 一一对应：
/// - 标题行：标题单行宽 + [_libraryViewSelectorPanelTitleFixedWidth]（`16×2`）；
/// - 选项行：最宽标签宽 + [_libraryViewSelectorTileFixedWidth]（112，拆解见该常量）
///   + [_libraryViewSelectorLabelBreathing]（8，见该常量）。
///
/// 必须实测而不是按字数估：面板要跟随应用内字号设置
/// （`MediaQuery.textScaler`）、语言切换（`.tl` 翻译）与当前字重 —— 任意一项变化
/// 都会让同一句话变宽或变窄，写死数值要么在默认状态空一大片，要么调大字号后
/// 挤坏文字。测量成本只是每次打开面板时几次 `TextPainter.layout`。
///
/// [minWidth] 默认取 [libraryViewSelectorPanelCompactMinWidth]（170）：两字档位
/// + 行固定件的硬底线是 148，170 才留出像正常对话框的呼吸；[maxWidth] 默认取
/// [libraryViewSelectorPanelMaxWidth]（280），即"内容再长也不超过标准面板宽"，
/// 字号极大时也只会回到改动前的宽度，不会无限撑满屏幕。
///
/// ## 什么时候才该调用它
///
/// 只有内容确实窄于标准 280 的调用方（收藏 / 图片收藏 / 回收站 / 更多操作）才按
/// 内容实测宽度传 `panelWidth`；内容本来就有 280 宽的页面（图集页「资源库显示
/// 设置」等）保持默认面板宽，不要顺手改成"测出来多少用多少"。
double libraryViewSelectorPanelWidthForLabels({
  required BuildContext context,
  required String title,
  required Iterable<String> labels,
  double minWidth = libraryViewSelectorPanelCompactMinWidth,
  double maxWidth = libraryViewSelectorPanelMaxWidth,
}) {
  assert(minWidth > 0, '面板最小宽度必须为正');
  assert(maxWidth >= minWidth, '面板最大宽度不得小于最小宽度');
  final textScaler = MediaQuery.textScalerOf(context);
  final textDirection = Directionality.of(context);

  double measure(String text, double fontSize, FontWeight fontWeight) {
    final painter = TextPainter(
      text: TextSpan(
        text: text.tl,
        style: TextStyle(fontSize: fontSize, fontWeight: fontWeight),
      ),
      textDirection: textDirection,
      textScaler: textScaler,
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  final titleWidth =
      measure(title, libraryViewSelectorPanelTitleFontSize, FontWeight.w500) +
          _libraryViewSelectorPanelTitleFixedWidth;
  var rowWidth = 0.0;
  for (final label in labels) {
    final labelWidth = measure(label, 14, FontWeight.w400);
    final neededRowWidth = labelWidth +
        _libraryViewSelectorTileFixedWidth +
        _libraryViewSelectorLabelBreathing;
    if (neededRowWidth > rowWidth) {
      rowWidth = neededRowWidth;
    }
  }
  final needed = titleWidth > rowWidth ? titleWidth : rowWidth;
  return needed.clamp(minWidth, maxWidth).toDouble();
}

/// 收藏页 / 图片收藏 / 回收站这类「只有本地 / 远程（或漫画 / 图集）两字档位」的
/// 紧凑面板宽度。
///
/// 与 [libraryViewSelectorPanelWidthForLabels] 是**同一条算式**（标题 + 最长标签
/// + 行固定件），只是把上限收到 [libraryViewSelectorPanelCompactMaxWidth]：
/// 默认中文 1 倍字号实测 170，字号调大后最多 200；再大就靠标题/标签换行兜底，
/// 不会溢出，也不至于让两字档位占掉大半屏。
double libraryViewSelectorCompactPanelWidth({
  required BuildContext context,
  required String title,
  required Iterable<String> labels,
}) =>
    libraryViewSelectorPanelWidthForLabels(
      context: context,
      title: title,
      labels: labels,
      maxWidth: libraryViewSelectorPanelCompactMaxWidth,
    );

/// 面板背景色：`colorScheme.surface`。
///
/// 为什么必须显式指定：M3 的 `Dialog` 默认背景是 `surfaceContainerHigh`（偏灰），
/// 而档位面板有锚点时走的 `showMenu` 用的是 `surface`——同一套面板在两条路径上
/// 会一个偏灰、一个偏白。更糟的是 `surfaceContainerHigh` 与选项行图标块的
/// `surfaceContainerHighest` 几乎同色，面板会糊成一块没有层次的灰板（用户对
/// 「更多操作」的原话是"灰灰的没有质感"）。统一成 `surface` 后，行内图标块才
/// 重新成为可分辨的浅灰块，面板也回到"页面底色上浮起的卡片"这一层次。
Color libraryViewSelectorPanelBackground(BuildContext context) =>
    Theme.of(context).colorScheme.surface;

/// 一个档位选项。
class LibraryViewSelectorEntry<T> {
  const LibraryViewSelectorEntry({
    required this.value,
    required this.label,
    required this.icon,
    this.enabled = true,
    this.disabledReason,
  });

  final T value;

  /// 完整档位名（例如 `本地已下载` / `远程 · 已下载`）。
  final String label;

  final IconData icon;

  /// 现在能不能选。
  ///
  /// 为假时**仍然列出来**（置灰 + 显示 [disabledReason]），而不是隐藏 ——
  /// 用户真机反馈过"找不到档位切换"，隐藏等于这个功能不存在。
  final bool enabled;

  /// 不可用的原因（例如 `远程服务不可用`）。[enabled] 为真时不显示。
  final String? disabledReason;
}

/// 档位面板里的一个选项（图集页与本组件共用这一份渲染）。
class LibraryViewSelectorTile<T> extends StatelessWidget {
  const LibraryViewSelectorTile({
    super.key,
    required this.entry,
    required this.selected,
    required this.onTap,
  });

  final LibraryViewSelectorEntry<T> entry;
  final bool selected;

  /// 选中回调；[LibraryViewSelectorEntry.enabled] 为假时不会被调用。
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    // 置灰用手动降透明度，而不是 `ListTile(enabled: false)`：后者会把选中底色
    // 一起变灰，用户就看不出"当前停在哪一档"。
    final titleColor = entry.enabled
        ? (selected ? colors.onSecondaryContainer : colors.onSurface)
        : colors.onSurface.withValues(alpha: 0.38);
    final iconColor = entry.enabled
        ? (selected ? colors.onSecondaryContainer : colors.onSurfaceVariant)
        : colors.onSurfaceVariant.withValues(alpha: 0.38);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: InkWell(
        borderRadius: BorderRadius.circular(libraryViewSelectorTileRadius),
        onTap: entry.enabled ? onTap : null,
        child: Container(
          constraints:
              const BoxConstraints(minHeight: libraryViewSelectorTileMinHeight),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: selected ? colors.secondaryContainer : Colors.transparent,
            borderRadius: BorderRadius.circular(libraryViewSelectorTileRadius),
          ),
          child: Row(
            children: <Widget>[
              Container(
                width: libraryViewSelectorIconBoxSize,
                height: libraryViewSelectorIconBoxSize,
                decoration: BoxDecoration(
                  color: selected
                      ? colors.surface.withValues(alpha: 0.65)
                      : colors.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  entry.icon,
                  size: libraryViewSelectorIconSize,
                  color: iconColor,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    Text(
                      entry.label.tl,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.w400,
                        color: titleColor,
                      ),
                    ),
                    if (!entry.enabled &&
                        (entry.disabledReason ?? '').isNotEmpty)
                      Text(
                        entry.disabledReason!.tl,
                        style: TextStyle(
                          fontSize: 11,
                          color: colors.onSurfaceVariant.withValues(alpha: 0.7),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 20,
                child: selected
                    ? Icon(
                        Icons.check_circle_rounded,
                        size: 20,
                        color: entry.enabled
                            ? colors.primary
                            : colors.primary.withValues(alpha: 0.5),
                      )
                    : null,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 面板内容（标题行 + 选项行 + 底部 8dp 留白）。
///
/// 档位选择器的 `showMenu` / `Dialog` 两条路径与收藏页「更多操作」面板共用这一份
/// 渲染：标题字号、标题内边距、行距、底部留白只有一处实现，三处不会分叉。
class LibraryViewSelectorPanelBody extends StatelessWidget {
  const LibraryViewSelectorPanelBody({
    super.key,
    required this.title,
    required this.children,
  });

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: libraryViewSelectorPanelTitlePadding,
            child: Text(
              title.tl,
              style: TextStyle(
                color: colors.onSurfaceVariant,
                fontSize: libraryViewSelectorPanelTitleFontSize,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          ...children,
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}

/// 弹出档位面板，返回用户选中的值（点外部/返回键取消时为 null）。
///
/// [anchorContext] 必须是**触发按钮自己的** `BuildContext`（不是外层 AppBar /
/// 工具条的）：面板要贴在真正被点的那个按钮下方，并在水平方向对齐它的边。
///
/// ## 为什么工具栏按钮必须传 [anchorContext]
///
/// 不传时走 `showDialog` + `Alignment.topRight`：面板**固定贴屏幕右上角**。
/// 触发按钮一旦不在右上角（抽屉工具栏、回收站顶栏、下载页工具条、收藏页多选
/// 条），面板就离按钮很远，用户会读成"点错按钮弹出别的东西"（2026-11-30 真机
/// 截图反馈，回收站档位与收藏页「更多操作」都是这个症状）。传了之后走 `showMenu`
/// 的锚点路径（[_showAnchoredLibraryPanel]）：按按钮 `RenderBox` 的实时矩形算
/// `RelativeRect`，面板顶边 = 按钮底边 + [libraryViewSelectorPanelAnchorGap]，
/// 水平方向按按钮左右剩余空间生长并对齐按钮边。
///
/// [panelWidth] 是面板宽度，默认 [libraryViewSelectorPanelMaxWidth]（280，与图集页
/// 「资源库显示设置」面板一致）。做成**可选参数**而不是把常量改小，是因为 280
/// 是按"三档 + 禁用原因说明"这类内容定的：图集页「资源库显示设置」等页面仍用它。
/// 只有内容明显更窄的页面才传更小的值，**不要手写数字**：短档位（两字）用
/// [libraryViewSelectorCompactPanelWidth]，标签更长的用
/// [libraryViewSelectorPanelWidthForLabels]，两者都按实际字号/翻译实测。
///
/// 收窄时**必须**同时压 `Dialog.constraints`：`Dialog` 自带默认约束
/// `BoxConstraints(minWidth: 280.0)`，只把内层 `ConstrainedBox` 的 maxWidth 改小
/// 没有用 —— 外层 minWidth 会把内层 maxWidth 顶回 280（`BoxConstraints.enforce`
/// 的 clamp 语义），面板仍是 280。
Future<T?> showLibraryViewSelector<T>({
  required BuildContext context,
  BuildContext? anchorContext,
  required String title,
  required List<LibraryViewSelectorEntry<T>> entries,
  required T selected,
  double panelWidth = libraryViewSelectorPanelMaxWidth,
}) {
  assert(panelWidth > 0, '档位面板宽度必须为正');
  final maxHeight = MediaQuery.sizeOf(context).height *
      libraryViewSelectorPanelMaxHeightFactor;

  /// 面板内容（两条路径共用）：档位行点一下就 `pop` 回传该档。
  List<Widget> rows(BuildContext panelContext) => <Widget>[
        for (final entry in entries)
          LibraryViewSelectorTile<T>(
            entry: entry,
            selected: entry.value == selected,
            onTap: () => Navigator.of(panelContext).pop(entry.value),
          ),
      ];

  Widget content(BuildContext panelContext) {
    return LibraryViewSelectorPanelBody(
      title: title,
      children: rows(panelContext),
    );
  }

  if (anchorContext != null) {
    return _showAnchoredLibraryPanel<T>(
      context: context,
      anchorContext: anchorContext,
      title: title,
      panelWidth: panelWidth,
      rows: rows,
    );
  }

  return showDialog<T>(
    context: context,
    barrierColor: Colors.transparent,
    builder: (dialogContext) {
      final colors = Theme.of(dialogContext).colorScheme;
      return Dialog(
        insetPadding: libraryViewSelectorPanelInset,
        alignment: Alignment.topRight,
        // 与 `showMenu` 路径同色同阴影：M3 `Dialog` 默认的 `surfaceContainerHigh`
        // 偏灰且没有阴影（`shadowColor` 默认为透明），会和菜单路径明显两个观感。
        backgroundColor: libraryViewSelectorPanelBackground(dialogContext),
        surfaceTintColor: Colors.transparent,
        elevation: libraryViewSelectorPanelElevation,
        shadowColor: colors.shadow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(libraryViewSelectorPanelRadius),
        ),
        // 见函数文档：不覆盖 `Dialog` 默认的 minWidth: 280，[panelWidth] 小于 280
        // 时会被外层 minWidth 顶回去。用 min=max=panelWidth 把宽度**钉死**，
        // 与默认 280 时的实际表现一致（内容再窄也只有 280）。
        constraints: BoxConstraints(
          minWidth: panelWidth,
          maxWidth: panelWidth,
          maxHeight: maxHeight,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: panelWidth,
            maxHeight: maxHeight,
          ),
          child: content(dialogContext),
        ),
      );
    },
  );
}

/// 锚点弹层：把面板挂在 [anchorContext] 对应控件下方（`showMenu` 路径的唯一实现）。
///
/// 档位选择器（[showLibraryViewSelector] 的锚点分支）与命令菜单
/// （[showLibraryCommandMenu]）都走这里：两个入口只有"行怎么点"不同，定位、外壳、
/// 边界 clamp 完全共用，不会一处修好、另一处还是旧算法。
///
/// ## 为什么必须是锚点路径，而不是固定 `Alignment.topRight` 的 Dialog
///
/// 面板要贴住真正触发它的按钮。按钮不在屏幕右上角时（抽屉工具栏、回收站顶栏、
/// 收藏页多选工具条），固定右上角的 `Dialog` 会让面板离按钮很远，看起来像
/// "点错按钮弹出别的东西"（2026-11-30 用户真机截图反馈）。
///
/// ## 边界怎么处理
///
/// 这里只负责给出按钮的**真实矩形**与间距，越界交给 `showMenu` 自己的布局：
/// `_PopupMenuRouteLayout` 依据 `RelativeRect` 的左右剩余空间决定面板"向左长"
/// 还是"向右长"（锚点靠右 → 面板右边缘对齐按钮右边缘；锚点靠左 → 左边缘对齐
/// 按钮左边缘），再把结果夹进屏幕安全区（四周留 8dp，另加 `MediaQuery.padding`）。
/// 所以面板靠近屏幕右边缘时不会跑出屏幕，也不会被硬压成负的 left/right ——
/// 这正是自建 `Dialog` + `insetPadding` 算不准的地方。
Future<T?> _showAnchoredLibraryPanel<T>({
  required BuildContext context,
  required BuildContext anchorContext,
  required String title,
  required double panelWidth,
  required List<Widget> Function(BuildContext panelContext) rows,
}) {
  assert(panelWidth > 0, '面板宽度必须为正');
  final maxHeight = MediaQuery.sizeOf(context).height *
      libraryViewSelectorPanelMaxHeightFactor;
  // 定位统一在 overlay 坐标系里算：按钮矩形相对 overlay，`RelativeRect` 的参考
  // 系也是「overlay 的 Offset.zero & size」，两边同一个坐标系才不会偏移。
  final overlay = Navigator.of(context, rootNavigator: true)
      .overlay!
      .context
      .findRenderObject()! as RenderBox;
  return showMenu<T>(
    context: context,
    useRootNavigator: true,
    // 每次布局都重新取按钮矩形（而不是在打开时算死一次）：面板打开期间工具栏
    // 可能因状态变化重排，锚点要跟着按钮的实际位置走。菜单路由是模态的，按钮
    // 在面板关闭前不会消失，所以 `findRenderObject()` 拿到的就是按下时那颗。
    positionBuilder: (context, constraints) {
      final button = anchorContext.findRenderObject()! as RenderBox;
      final origin = button.localToGlobal(Offset.zero, ancestor: overlay);
      return RelativeRect.fromRect(
        Rect.fromLTWH(
          origin.dx,
          origin.dy + button.size.height + libraryViewSelectorPanelAnchorGap,
          button.size.width,
          0,
        ),
        Offset.zero & overlay.size,
      );
    },
    color: libraryViewSelectorPanelBackground(context),
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(libraryViewSelectorPanelRadius),
    ),
    menuPadding: EdgeInsets.zero,
    constraints: BoxConstraints(
      maxWidth: panelWidth,
      maxHeight: maxHeight,
    ),
    items: <PopupMenuEntry<T>>[
      PopupMenuItem<T>(
        // 整块面板放在**一个不参与选中的菜单项**里：面板自己画行与禁用态，
        // 点击语义由行内 `InkWell` 决定（见 [LibraryViewSelectorTile]），菜单项
        // 本身既不响应点击也不会在点禁用行时关闭面板。
        enabled: false,
        padding: EdgeInsets.zero,
        height: 0,
        child: SizedBox(
          // 菜单宽度由 `constraints.maxWidth` 封顶、由这一行的固有宽度定值；
          // 两处都用同一个 [panelWidth]，面板才会真的等于它。
          width: panelWidth,
          child: Builder(
            builder: (panelContext) => LibraryViewSelectorPanelBody(
              title: title,
              children: rows(panelContext),
            ),
          ),
        ),
      ),
    ],
  );
}

/// 弹出**命令菜单**面板（一次性命令，没有「当前选中档」），返回用户点中的值
/// （点外部/返回键取消时为 null）。
///
/// 与 [showLibraryViewSelector] 的区别只在内容语义：本函数不接 `selected`，
/// 每行一律按未选中渲染（无 `secondaryContainer` 铺底、无勾）。外壳、宽度、
/// 锚点定位与边界 clamp 完全走同一条 `showMenu` 路径
/// （[_showAnchoredLibraryPanel]），所以两种面板在任何按钮上弹出时都贴同一个
/// 按钮、同一种观感。
///
/// ## 为什么不再由调用方自建 `Dialog`（收藏页「更多操作」曾是那样）
///
/// `Dialog` 只有 9 宫格 `alignment`，`insetPadding` 又必须写死四边留白；想
/// "水平贴按钮"就得自己按锚点算 `left`，而按钮右边还有别的按钮时（「更多」右边
/// 是「删除」），算出的大 `right` 在窄屏 / 大字号下会越界或被压成负值。这正是
/// 2026-11-30 用户真机截图的症状：面板固定贴屏幕右上角，与「更多」按钮错位。
/// `showMenu` 用 `RelativeRect` 表达锚点，水平和垂直一次解决，越界由框架 clamp。
///
/// [entries] 里的禁用项照样列出（置灰 + [LibraryViewSelectorEntry.disabledReason]），
/// 点了不关闭面板 —— 与档位面板同一套行渲染 [LibraryViewSelectorTile] 保证表现
/// 一致。
Future<T?> showLibraryCommandMenu<T>({
  required BuildContext context,
  required BuildContext anchorContext,
  required String title,
  required List<LibraryViewSelectorEntry<T>> entries,
  double panelWidth = libraryViewSelectorPanelMaxWidth,
}) {
  assert(entries.isNotEmpty, '命令面板至少要有一项');
  return _showAnchoredLibraryPanel<T>(
    context: context,
    anchorContext: anchorContext,
    title: title,
    panelWidth: panelWidth,
    // 命令菜单没有「当前选中项」：一律按未选中渲染。禁用行的 `onTap` 会被
    // [LibraryViewSelectorTile] 置空（行自己判断 `entry.enabled`），所以这里
    // 统一给"点中即 pop 回传"的闭包，不需要每个调用方再包一层判断。
    rows: (panelContext) => <Widget>[
      for (final entry in entries)
        LibraryViewSelectorTile<T>(
          entry: entry,
          selected: false,
          onTap: () => Navigator.of(panelContext).pop(entry.value),
        ),
    ],
  );
}

/// 工具栏上的档位按钮：图标 = 当前档，点击弹出 [showLibraryViewSelector]。
///
/// ⚠️ **只有一项时也照常显示**（不要改成"少于两项就隐藏"）：
/// 远程不可用时可供选择的档位可能少到只剩一项，而按钮一旦消失，用户就会以为
/// 档位功能被删了 —— 这正是 36 号第一轮真机反馈的原始症状。
class LibraryViewSelectorAction<T> extends StatelessWidget {
  const LibraryViewSelectorAction({
    super.key,
    required this.title,
    required this.entries,
    required this.selected,
    required this.onSelected,
    this.panelWidth = libraryViewSelectorPanelMaxWidth,
  });

  /// 面板标题（也用作按钮 tooltip），例如 `已下载 · 档位`。
  final String title;

  final List<LibraryViewSelectorEntry<T>> entries;
  final T selected;
  final ValueChanged<T> onSelected;

  /// 面板宽度（透传给 [showLibraryViewSelector]）。
  ///
  /// 默认 280 与既有页面一致；这里**只是透传**，不给本按钮另定数值 —— 宽度属于
  /// "内容多宽"的判断，由使用方按自己的档位文案决定。
  final double panelWidth;

  IconData get _currentIcon {
    for (final entry in entries) {
      if (entry.value == selected) {
        return entry.icon;
      }
    }
    return entries.isEmpty ? Icons.tune : entries.first.icon;
  }

  @override
  Widget build(BuildContext context) {
    if (entries.isEmpty) {
      return const SizedBox.shrink();
    }
    // 用 `Builder` 拿**按钮自己**的 `BuildContext` 当 `anchorContext`：点击后
    // 面板按这颗按钮的 `RenderBox` 定位（贴按钮下方 + 水平对齐按钮边），而不是
    // 固定贴屏幕右上角。不能用外层 `context` 代替：`Builder` 的 context 对应
    // 按钮这棵子树，`findRenderObject()` 会走到按钮的渲染盒；外层的 context 属于
    // 整条 AppBar / 工具条，位置会跟整条栏走。
    return Builder(
      builder: (buttonContext) {
        return IconButton(
          icon: Icon(_currentIcon),
          tooltip: title.tl,
          onPressed: () async {
            final picked = await showLibraryViewSelector<T>(
              context: context,
              anchorContext: buttonContext,
              title: title,
              entries: entries,
              selected: selected,
              panelWidth: panelWidth,
            );
            if (picked == null || picked == selected) {
              return;
            }
            onSelected(picked);
          },
        );
      },
    );
  }
}
