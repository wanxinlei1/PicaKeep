import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'package:picakeep/components/comic_selection_frame.dart';

/// 收藏页「组」内容页里的一格收藏夹。
///
/// 只吃显示参数 + 回调，不 import 任何数据层：网格本身由调用方用组快照拼，
/// 因此这个卡片可以在没有数据库的环境里单独测量（见
/// `test/local_favorite_groups_ui_test.dart` 的几何断言）。
///
/// 视觉已回落到历史（提交 `1362e97`，V1.9.98）的**紧凑行式**：透明底、圆角 10、
/// 实心 `folder` 图标 + 夹名 15 + 数量胶囊，1 倍字号下整行 48 dp。不再有
/// 「卡片式」的容器底色、勾选圈和尾部 ⋮ 按钮。
///
/// ## 手势分工（两个入口，不要互相抢）
///
/// - **点击** = 打开该夹内容；多选态下 = 切换该夹选中；
/// - **长按 / 右键** = 普通态弹出该夹菜单（首项「多选」，其后重命名 / 更新卡片
///   信息 / 移动到分组 / 复制到分组 / 删除）；多选态下 = 切换该夹选中。
///
/// ## 为什么去掉 ⋮ 按钮
///
/// 那个按钮是 44 dp 的独立触控目标（`padded` 再套 4 dp 时更糟），把行高从历史
/// 的 48 顶到 64，一屏能看到的夹少三分之一；而它承载的菜单一天也用不上几次。
/// 长按是收藏夹 / 已下载页的既有习惯，且**完全不占布局**。
///
/// 代价是菜单入口对读屏和新手不可见，所以卡片额外挂了一条
/// `Semantics(hint: '长按管理此收藏夹')` 作零视觉噪音的兜底。**不要**改成
/// `Tooltip`：它在移动端默认就靠**长按**触发，会和卡片的菜单长按抢同一个
/// 手势（两者的 `LongPressGestureRecognizer` 在同一子树上竞争）。
///
/// 长按只有一个实现位置（见 [build]）：有菜单可弹时挂在 `GestureDetector` 的
/// `onLongPressStart`（要 `globalPosition` 给 `showMenu` 定位），没有菜单可弹时
/// 退回 `InkWell.onLongPress`（选择语义）。两者按 `onMenu == null` **互斥**挂载，
/// 不会出现两个 `LongPressGestureRecognizer` 互相竞争（表现为"长按有时进
/// 多选、有时弹菜单"）。
class FavoriteGroupFolderTile extends StatelessWidget {
  const FavoriteGroupFolderTile({
    super.key,
    required this.folderName,
    required this.count,
    required this.onTap,
    required this.onLongPress,
    this.onMenu,
    this.selected = false,
    this.selecting = false,
    this.busy = false,
    this.trailingLabel,
  });

  /// 逻辑夹名（跨库同名合并后的显示身份）。
  final String folderName;

  /// 该夹条目数（由组快照直接给出，卡片不自己查库）。
  final int count;

  final VoidCallback onTap;

  /// 长按没有菜单可弹时的语义：进入多选，或（多选态下）切换该夹的选中。
  ///
  /// 有 [onMenu] 时**不会**走到这里——普通态长按是弹菜单，不是进多选。
  final VoidCallback onLongPress;

  /// 长按 / 右键弹出菜单；参数是手势的全局位置（用于 `showMenu` 定位）。
  ///
  /// 为 null 时卡片不挂菜单入口，长按退回 [onLongPress] 的选择语义
  /// （多选态、以及只关心选择的宿主如测试预览就是这种情况）。
  final void Function(Offset globalPosition)? onMenu;

  /// 是否为「当前打开的夹」或「多选中」。只影响绘制与语义，不改任何布局量。
  final bool selected;

  /// 是否处于多选态。只影响读屏文案（"已选中 / 未选中"），不再画勾选圈。
  final bool selecting;

  /// 结构操作进行中：禁止点击/长按，读屏关掉 enabled。
  final bool busy;

  /// 数量胶囊右侧的补充信息（例如"待新建"）；通常为 null。
  final String? trailingLabel;

  /// 卡片最小高度。48 dp 是历史抽屉行 / 夹网格的真实行高（`1362e97`）。
  static const double minHeight = 48;

  /// 卡片圆角。与 `ComicSelectionFrame` 的 `radius` 必须一致，框才与卡片同心。
  static const double _radius = 10;

  /// 卡片上下内边距之和（`EdgeInsets.symmetric(vertical: 8)`）。
  ///
  /// 上界由"1 倍字号必须正好落在 [minHeight]"卡死：夹名样式是 `bodyLarge`
  /// 只把字号改成 15，`height` 倍率 1.5 仍在，所以夹名一行是 `15 × 1.5 = 22.5`。
  /// [heightFor] 再加这条内边距与 2.4 的描边余量，超过 48 就会被 ceil 到 52：
  /// `22.5 + p + 2.4 ≤ 48` ⇒ `p ≤ 23.1`，所以 1 倍字号这一档**任何** p ≤ 23 都
  /// 被 [minHeight] 兜住，取多取少都是 48。
  ///
  /// 真正决定 p 的是**大字号**：p 越大，2 倍字号的行高抬得越高。
  /// - p = 16：`45 + 16 + 2.4 = 63.4` → 64，与本卡片改造前的大字号行高一致，
  ///   外层网格（`main_favorites_page.dart` 的 `_buildGroupFlow`）的高度预算、
  ///   以及依赖它的 320 dp / 2 倍字号用例都不必跟着动；
  /// - p = 24（曾按 `bodyLarge` 行高 ≈21 估的方案）：1 倍字号会变成
  ///   `22.5 + 24 + 2.4 = 48.9` → **52**，反而偏离"48 行高"。
  ///
  /// 行内文字本来就被 `Row` 的 `CrossAxisAlignment.center` 垂直居中，所以
  /// 内边距只影响算出来的高度，不影响观感。
  static const double _verticalPadding = 16;

  /// 描边预留高度（`ComicSelectionFrame` 的描边宽 1.2，上下各一条）。
  ///
  /// 该组件的 `DecoratedBox` 本身不参与布局，但 [heightFor] 里仍保留这 2.4 的
  /// 余量：一旦它按 `Container` 语义真的把子组件挤窄 1.2/边，48 行高里不会
  /// 立刻吃掉内容。
  static const double _verticalBorder = 2.4;

  /// 夹名样式：**只改字号**，其余（`fontFamily` / `height` / 字重）沿用主题。
  ///
  /// 不能写成裸 `TextStyle(fontSize: 15)`：那是替换语义，会丢掉 `fontFamily`
  /// （中文变豆腐块）与 `height` 倍率 —— [heightFor] 量到的行高会与实际渲染
  /// 不一致，2 倍字号下重新溢出。
  static TextStyle? _nameStyleOf(ThemeData theme) =>
      theme.textTheme.bodyLarge?.copyWith(fontSize: 15);

  /// 按当前字号算出卡片真正需要的高度。
  ///
  /// 1 倍字号下是 [minHeight]（48）：见 [_verticalPadding] 的算式。
  ///
  /// 2 倍字号下夹名一行就有 ~45 dp，写死 48 会裁切并抛 `RenderFlex overflowed`。
  /// 所以**不要硬编码 48**：网格调用方必须用这个函数算 `mainAxisExtent`，
  /// 让行高随字号自然抬升（2 倍字号 64），而不是缩系统字号或缩小内边距。
  ///
  /// 行高用 [TextPainter] 按**真实解析后的样式**量，不猜 `height` 系数：中文字体
  /// 与测试字体的 ascent/descent 不同，写死倍率在换字体后会重新溢出。
  ///
  /// 只算「夹名」这一行：[trailingLabel] 目前没有调用方传值（组页网格只显示
  /// 夹名 + 数量胶囊），真要用第二行时这里必须一起加上 `labelSmall` 的行高，
  /// 否则又会在 2 倍字号下裁切。
  static double heightFor(BuildContext context) {
    final theme = Theme.of(context);
    final textScaler = MediaQuery.textScalerOf(context);

    double lineHeightOf(TextStyle? style) {
      final painter = TextPainter(
        text: TextSpan(text: '夹', style: style),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
        maxLines: 1,
      )..layout();
      final height = painter.height;
      painter.dispose();
      return height;
    }

    final textHeight = lineHeightOf(_nameStyleOf(theme));
    final needed = textHeight + _verticalPadding + _verticalBorder;
    final floor = math.max(minHeight, needed);
    // 向上取到 4 dp：栅格行高出现小数会让相邻行在不同字号下抖动。
    return (floor / 4).ceilToDouble() * 4;
  }

  /// 数量胶囊的最小宽度（与抽屉版一致，保证两位数也不跳）。
  static const double _countBadgeMinWidth = 28;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final nameStyle = _nameStyleOf(theme);
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final menu = onMenu;
    final longPress = onLongPress;

    // 底色**恒透明**（历史行式）：选中只由 `ComicSelectionFrame` 的描边表达，
    // 图标与数量胶囊的颜色也不随选中变化 —— 选中态不改变任何布局量，也不
    // 制造第二套配色。
    final body = AnimatedContainer(
      duration:
          reduceMotion ? Duration.zero : const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
      constraints: const BoxConstraints(minHeight: minHeight),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(_radius),
      ),
      child: Row(
        children: [
          // 实心 `folder` 恒常：历史行式里选中不换图标（选中由描边表达）。
          Icon(Icons.folder, size: 24, color: scheme.secondary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  folderName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: nameStyle,
                ),
                if (trailingLabel != null)
                  Text(
                    trailingLabel!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurface.withValues(alpha: 0.7),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            constraints: const BoxConstraints(minWidth: _countBadgeMinWidth),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: scheme.primaryContainer,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              '$count',
              textAlign: TextAlign.center,
              style: theme.textTheme.labelSmall?.copyWith(
                fontSize: 12,
                color: scheme.onPrimaryContainer,
              ),
            ),
          ),
        ],
      ),
    );

    // 选中态用统一组件（描边 `primary@.75` 1.2 + 填充 `primary@.14`），
    // 与已下载 / 下载管理器同款。
    //
    // `margin: EdgeInsets.zero` 是必需的：它默认上下各 2 dp（共 4），会真的从
    // 行高里吃掉 4 —— 2 倍字号下夹名 45 + 上下内边距 16 = 61，而 `heightFor`
    // 给出的行高只有 64，扣掉这 4 就只剩 60 < 61，直接抛 `RenderFlex overflowed`。
    // 框贴卡片外沿、圆角同为 [_radius]，视觉上仍然是"贴边"（该组件的
    // `DecoratedBox` 本来也不参与布局）。
    final framed = ComicSelectionFrame(
      selected: selected,
      radius: _radius,
      margin: EdgeInsets.zero,
      duration: reduceMotion ? Duration.zero : kComicSelectionFrameDuration,
      child: body,
    );

    return Semantics(
      button: true,
      selected: selected,
      enabled: !busy,
      label: selecting
          ? '$folderName，$count 部漫画，${selected ? "已选中" : "未选中"}'
          : '$folderName，$count 部漫画',
      // ## hint 必须跟着真实行为分态（说反话比没有更糟）
      //
      // 这条 hint 是去掉 ⋮ 之后**唯一**的可发现性通道，所以不能无条件挂一句
      // 固定文案：多选态（或没有菜单可弹的宿主）时长按照样是"切换选中"
      // —— 此时卡片上的 `onLongPressStart` 是 null，`InkWell.onLongPress`
      // 才是活的，读屏却念"长按管理此收藏夹"，提示与行为相反。
      //
      // 三种情况各自的取值（与紧邻的 `label` 已按 `selecting` 分两态保持一致）：
      // - `busy`：`enabled: false` 已经表达"现在不能操作"，再加 hint 是噪音；
      // - `selecting`：长按/单击都切换选中，所以提示**点击**（不是双击）——
      //   实际交互是 `onTap` → `_toggleSelected`，一次点击即可；
      // - 普通态且没有菜单可弹（`menu == null`）：没有入口可提示，返回 null，
      //   而不是给一句用户做不到的指示；
      // - 普通态且有菜单：`GestureDetector.onLongPressStart` 会经
      //   `_getLongPressHandler` 注册 `SemanticsAction.longPress`，这条 hint
      //   是真能触发的。
      hint: busy
          ? null
          : selecting
              ? '点击切换选中'
              : (menu == null ? null : '长按管理此收藏夹'),
      child: GestureDetector(
        // 普通态长按 / 右键（桌面）弹菜单：位置就是手势落点。
        onLongPressStart: busy || menu == null
            ? null
            : (details) => menu(details.globalPosition),
        onSecondaryTapDown: busy || menu == null
            ? null
            : (details) => menu(details.globalPosition),
        behavior: HitTestBehavior.opaque,
        // ## 为什么必须自带一个透明 `Material`
        //
        // 真机截图里数量胶囊旁出现过一个**白色圆圈**，根因就在这里：
        // `InkWell` 的水波纹/高光由最近的 `Material` 祖先绘制；卡片自己不带
        // `Material` 时，墨水会跑到更上层的 `Material`（收藏页抽屉/`Scaffold`）
        // 上，而 `InkResponse` 的 `highlightShape` 默认是 `BoxShape.circle`
        // ——于是"按下卡片"会在这块共享表面上画出一个**尺寸固定、位置脱节**
        // 的圆盘，看起来就是胶囊边上多了个白圈。
        //
        // 自带一层透明 `Material` 把墨水关进卡片边界，再用 `customBorder`
        // 把 splash 与 highlight 的形状**同时**钉成卡片圆角矩形：
        // 高光/波纹从此只会在卡片形状内出现，不可能再画成圆盘。
        //
        // 注意：`InkWell` 构造函数**没有** `highlightShape` 参数（那是
        // `InkResponse` 的，`InkWell` 未对外暴露），所以这里用 `customBorder`
        // （`ShapeBorder`）——它同时定义 splash 与 highlight 的形状。
        // 也不再保留 `borderRadius`：`customBorder` 已覆盖形状，两者并存只会
        // 让"以哪个为准"变含糊。
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            customBorder: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(_radius),
            ),
            onTap: busy ? null : onTap,
            // 只有"没有菜单可弹"时长按才归选择语义（多选态 / 无菜单宿主），
            // 与上面的 `onLongPressStart` 互斥，两个识别器不会同时存在。
            onLongPress: busy || menu != null ? null : longPress,
            child: framed,
          ),
        ),
      ),
    );
  }
}

/// 组内容页里"该组还没有收藏夹"时的空态。
///
/// 给**可执行的下一步**（新建收藏夹 / 把已有夹移进来），而不是只写一句
/// "这里什么都没有"——后者在分组页里会让人以为数据丢了。
class FavoriteGroupEmptyState extends StatelessWidget {
  const FavoriteGroupEmptyState({
    super.key,
    required this.onCreateFolder,
    required this.onMoveFolder,
    this.hasAnyFolderElsewhere = true,
  });

  final VoidCallback onCreateFolder;

  /// 打开"从其它组移入"的选择器。
  final VoidCallback onMoveFolder;

  /// 全库是否还有别的夹：没有时"移入"没有意义，直接隐藏该按钮。
  final bool hasAnyFolderElsewhere;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.folder_off_outlined,
              size: 56,
              color: theme.colorScheme.outline,
            ),
            const SizedBox(height: 12),
            Text(
              '这个分组还没有收藏夹',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyLarge,
            ),
            const SizedBox(height: 4),
            Text(
              '漫画不会丢：移动收藏夹只改它属于哪个组',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: onCreateFolder,
                  icon: const Icon(Icons.create_new_folder_outlined),
                  label: const Text('新建收藏夹'),
                ),
                if (hasAnyFolderElsewhere)
                  OutlinedButton.icon(
                    onPressed: onMoveFolder,
                    icon: const Icon(Icons.drive_file_move_outline),
                    label: const Text('移入收藏夹'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
