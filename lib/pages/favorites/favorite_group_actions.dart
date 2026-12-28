import 'package:flutter/material.dart';

import 'package:picakeep/components/animated_segmented_control.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/foundation/local_favorite_group_models.dart';

/// 收藏分组 UI 的共享动作与小部件。
///
/// 这一层只做**界面编排**：所有持久化都交给 `LocalFavoriteGroupService`，并且
/// 一律 `await` 到持久完成之后才认为成功。它不缓存快照、不自己算归属，也不
/// 另造副本命名——那些属于数据层契约。
///
/// 三条必须遵守的界面规则：
/// 1. **失败提示用仍然 mounted 的父 context**：操作对话框/底部面板先关闭，
///    提示由调用方用自己那个还活着的 context 弹出（否则 SnackBar 随对话框
///    销毁而消失，用户什么都看不到）。
/// 2. **成功必须在 await 之后**：没有 `await` 完就报"已完成"，用户重启会看到
///    数据没变（或半截结果）。
/// 3. **默认组不可删**：删除入口自己也要拦一道，不能只靠数据层抛异常。

/// 收藏夹菜单里的动作标识（`showMenu` 的返回值）。
///
/// 放在这一层而不是某个页面里，是因为一个菜单会**跨两个角色**：
/// `MainFavoritesPage` 负责弹出并执行（它持有快照与结构操作执行器），
/// `FavoriteGroupPager` 只接住其中 [FolderMenuAction.multiSelect] 一项——
/// 那一项要改的是它自己的 `_selecting` / `_selected` 私有状态，页面拿不到。
/// 两侧共用同一个枚举，避免各自维护字符串标识而悄悄错位。
enum FolderMenuAction {
  /// 进入多选并把该夹选中；由 pager 自己处理，页面不需要执行器。
  multiSelect,
  rename,
  updateCards,
  move,
  copy,
  delete,
}

// ───────────────────────── 自定义菜单外观（设计稿 .menu*） ─────────────────────────
//
// 夹菜单（`main_favorites_page._showFolderMenu`）与组管理菜单
// （`main_favorites_page._buildGroupManageEntry`）**共用这一套**，避免两套实现
// 各自漂移。规格逐项对应 `design/favorite-ops-light/app.css` 的 `.menu*` 规则：
//
//   .menu            宽 216 / padding 6 / 圆角 16 / surface-lowest / 大阴影
//   .menu__head      padding 6·8·8 / 下边框 1 / 字号 12.5 / muted
//   .menu__item      min-height 44 / 左右 8 / 图标间距 8 / 圆角 8 / 字号 14
//   .menu__item--danger          文字与图标 error；hover 用 errorContainer
//   .menu__hint      margin-left auto + padding-left 8 / 字号 11 / muted
//   .menu__sep       高 1 / 上下 margin 4 / outlineVariant
//   .menu__note      padding 6·8·4 / 字号 12.5 / muted
//
// 所有颜色都取 `colorScheme`，**不从设计稿抄十六进制**（设计稿的蓝色是品牌色，
// 应用要用动态取色的 primary）。

/// 菜单容器宽度（设计稿 `.menu { width: 216px }`）。
const double kFavoriteMenuWidth = 216;

/// 菜单容器内边距（`.menu { padding: 6px }`）。
const double kFavoriteMenuPadding = 6;

/// 菜单容器圆角（`--radius-lg` = 16）。
const double kFavoriteMenuRadius = 16;

/// 菜单项最小高度（`--touch` = 44），保证触控下限。
const double kFavoriteMenuItemMinHeight = 44;

/// 菜单项圆角（`--radius-sm` = 8）。
const double kFavoriteMenuRadiusSm = 8;

/// 菜单项左右内边距（`.menu__item { padding: 0 8px }`）。
const double kFavoriteMenuItemPadH = 8;

/// 菜单项图标与文字的间距（`--space-2` = 8）。
const double kFavoriteMenuItemGap = 8;

/// 菜单项图标尺寸（设计稿里每个 `<svg width="18" height="18">`）。
const double kFavoriteMenuIconSize = 18;

/// 菜单标题行 / 底部说明的字号（`--text-sm` = 12.5）。
const double kFavoriteMenuHeadFontSize = 12.5;

/// 菜单项文字字号（`--text-md` = 14）。
const double kFavoriteMenuItemFontSize = 14;

/// 右侧提示小字字号（`--text-xs` = 11）。
const double kFavoriteMenuHintFontSize = 11;

/// 菜单里的一项。
@immutable
class FavoriteMenuItemSpec<T> {
  const FavoriteMenuItemSpec({
    required this.value,
    required this.icon,
    required this.label,
    this.hint,
    this.danger = false,
    this.enabled = true,
  });

  /// 选中后回传给调用方的动作标识。
  final T value;
  final IconData icon;
  final String label;

  /// 右侧灰色小字（设计稿 `.menu__hint`，如「3 个可选」）。
  final String? hint;

  /// 危险项（删除）：文字/图标用 `error`，悬浮底色用 `errorContainer`。
  final bool danger;

  /// 置灰项：不可点，也不回传（用于"默认组不可删"这类场景）。
  final bool enabled;
}

/// 菜单的**内容排版**：标题行 + 已排好的行 + 底部说明。
///
/// 它只负责"长什么样"（设计稿 `.menu__head` / `.menu__item` / `.menu__note` 的
/// 排列），底色、圆角、阴影由外层 `_FavoriteMenuSurface` 画；定位、点外部关闭、
/// 返回动作值由 [showFavoriteMenu] 负责。三者分开是为了让夹菜单与组管理菜单
/// **共用同一份外观**而各自只决定内容。
class FavoriteMenuPanel extends StatelessWidget {
  const FavoriteMenuPanel({
    super.key,
    required this.children,
    this.head,
    this.note,
  });

  /// 已经排好的行（`FavoriteMenuActionRow` / [`FavoriteMenuSeparator`]）。
  final List<Widget> children;

  /// 标题行：左侧说明文字 + 需要加粗的部分（设计稿 `.menu__head`）。
  final FavoriteMenuHead? head;

  /// 底部说明（设计稿 `.menu__note`，组菜单用「默认分组不可删除」）。
  final String? note;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      width: kFavoriteMenuWidth,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (head != null) head!,
          ...children,
          if (note != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                kFavoriteMenuItemPadH,
                6,
                kFavoriteMenuItemPadH,
                4,
              ),
              child: Text(
                note!,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      fontSize: kFavoriteMenuHeadFontSize,
                      height: 1.45,
                      color: scheme.onSurfaceVariant,
                    ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 标题行（`.menu__head`）：「收藏夹 **单行本** · 18 本」这种一句话。
class FavoriteMenuHead extends StatelessWidget {
  const FavoriteMenuHead(
      {super.key, this.prefix = '', this.emphasis, this.suffix});

  /// 加粗前的说明文字。默认空串：只有夹菜单有这一段（「收藏夹 」），
  /// 组菜单的标题直接以主体开头（「**分组管理** · 4 个分组」），所以它必须
  /// 可选——设成 required 只会逼调用处传一个空字符串。
  final String prefix;

  /// 加粗的主体（夹名 / 「分组管理」）。
  final String? emphasis;

  /// 加粗之后的部分（「· 18 本」）。
  final String? suffix;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final base = Theme.of(context).textTheme.bodySmall?.copyWith(
          fontSize: kFavoriteMenuHeadFontSize,
          height: 1.45,
          color: scheme.onSurfaceVariant,
        );
    return Container(
      margin: const EdgeInsets.only(bottom: 4),
      padding: const EdgeInsets.fromLTRB(
        kFavoriteMenuItemPadH,
        6,
        kFavoriteMenuItemPadH,
        8,
      ),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: scheme.outlineVariant)),
      ),
      // 用 `Text.rich` 而不是拼字符串：只有主体加粗，颜色也要分两段。
      // 每一段都 `.copyWith` 自主题样式，保住 fontFamily（中文豆腐块防线）。
      child: Text.rich(
        TextSpan(
          style: base,
          children: [
            if (prefix.isNotEmpty) TextSpan(text: prefix),
            if (emphasis != null)
              TextSpan(
                text: emphasis,
                style: base?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
            if (suffix != null) TextSpan(text: suffix),
          ],
        ),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}

/// 菜单项（`.menu__item`）：图标 + 文字 +（可选）右侧提示。
class FavoriteMenuActionRow extends StatelessWidget {
  const FavoriteMenuActionRow({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.hint,
    this.danger = false,
    this.enabled = true,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final String? hint;
  final bool danger;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final foreground = danger ? scheme.error : scheme.onSurface;
    final iconColor = danger ? scheme.error : scheme.onSurfaceVariant;
    return Opacity(
      opacity: enabled ? 1 : 0.45,
      child: InkWell(
        // 圆角 8、无胶囊底；悬浮/按下的底色由 `InkWell` 在 `Material` 上画，
        // 与设计稿 `:hover { background: var(--color-surface-2) }` 同义。
        borderRadius: BorderRadius.circular(kFavoriteMenuRadiusSm),
        onTap: enabled ? onTap : null,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minHeight: kFavoriteMenuItemMinHeight,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: kFavoriteMenuItemPadH,
            ),
            child: Row(
              children: [
                Icon(icon, size: kFavoriteMenuIconSize, color: iconColor),
                const SizedBox(width: kFavoriteMenuItemGap),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontSize: kFavoriteMenuItemFontSize,
                      height: 1.3,
                      color: foreground,
                    ),
                  ),
                ),
                if (hint != null)
                  Padding(
                    padding: const EdgeInsets.only(
                      left: kFavoriteMenuItemPadH,
                    ),
                    child: Text(
                      hint!,
                      maxLines: 1,
                      softWrap: false,
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontSize: kFavoriteMenuHintFontSize,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 分隔线（`.menu__sep`）：高 1、上下 margin 4。
class FavoriteMenuSeparator extends StatelessWidget {
  const FavoriteMenuSeparator({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Divider(
        height: 1,
        thickness: 1,
        color: Theme.of(context).colorScheme.outlineVariant,
      ),
    );
  }
}

/// 弹出**设计稿样式**的菜单，返回用户选中的值；点外部 / 返回键返回 null。
///
/// ## 为什么用 `showGeneralDialog` 而不是 `showMenu`
///
/// 设计稿的盘面是「一张 216 宽、16 圆角、6 内边距的卡片，里面标题行 + 若干行
/// + 分隔线 + 底部说明」，各项是**自绘的行**（自己的圆角、悬浮底色、危险色）。
/// `showMenu` 的每一项都是一个 `PopupMenuItem`，它自带 `InkWell` 与
/// `ListTileTheme`，把自绘行塞进去会出现两层可点区域竞争、并且无法让多行共享
/// 同一个圆角盘面（每项各画一层）。所以这里自己开一个透明路由，盘的定位、
/// 外围点击关闭、返回值的三件事都显式实现，反而更可控。
///
/// 三件必须保住的行为：
/// 1. **跟随锚点**：用锚点与屏幕边界算盘面左上角，贴边时自动翻到另一侧，
///    与 `showMenu` 的翻转规则同义；
/// 2. **点外部关闭**：`ModalBarrier` 满屏 + `pop(null)`；
/// 3. **返回 enum**：每一行 `pop(item.value)`，取消一律 null。
Future<T?> showFavoriteMenu<T>({
  required BuildContext context,
  required Offset globalPosition,
  required List<FavoriteMenuItemSpec<T>> items,
  FavoriteMenuHead? head,
  String? note,
}) {
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: '关闭菜单',
    // 透明：盘面自己画底色（`surfaceContainerLowest`）与阴影。
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 120),
    pageBuilder: (dialogContext, _, __) {
      final media = MediaQuery.of(dialogContext);
      final size = media.size;
      // 盘面尺寸：宽度固定 216；高度按内容估一个保守值用于翻转判断，
      // 真实高度由内容决定（`Column` 自适应）。
      final estimatedHeight = FavoriteMenuLayout.estimateHeight(
        head: head != null,
        note: note != null,
        itemCount: items.length,
      );
      final left = FavoriteMenuLayout.horizontalOf(
        anchor: globalPosition,
        screenWidth: size.width,
      );
      final top = FavoriteMenuLayout.verticalOf(
        anchor: globalPosition,
        screenHeight: size.height,
        estimatedHeight: estimatedHeight,
      );
      return Stack(
        children: [
          Positioned(
            left: left,
            top: top,
            child: _FavoriteMenuSurface(
              head: head,
              note: note,
              children: [
                for (final item in items)
                  FavoriteMenuActionRow(
                    icon: item.icon,
                    label: item.label,
                    hint: item.hint,
                    danger: item.danger,
                    enabled: item.enabled,
                    onTap: () => Navigator.of(dialogContext).pop(item.value),
                  ),
              ],
            ),
          ),
        ],
      );
    },
    transitionBuilder: (dialogContext, animation, _, child) {
      return FadeTransition(opacity: animation, child: child);
    },
  );
}

/// 菜单盘面的定位算式（纯函数，可单独推理，不藏在 widget 里）。
class FavoriteMenuLayout {
  const FavoriteMenuLayout._();

  /// 盘面与屏幕边缘的最小间距。
  static const double screenMargin = 8;

  /// 竖直方向一项的高度（`minHeight 44`），用于估算总高以决定向上/向下展开。
  static const double itemExtent = kFavoriteMenuItemMinHeight;

  /// 标题行高度估算（padding 6+8 + 一行 12.5×1.45）。
  static const double headExtent = 36;

  /// 底部说明高度估算（padding 6+4 + 一行 12.5×1.45）。
  static const double noteExtent = 30;

  /// 分隔线占位（1 + 上下 4）。
  static const double separatorExtent = 9;

  /// 估算盘面总高。只用于"往上还是往下展开"，不参与实际布局。
  static double estimateHeight({
    required bool head,
    required bool note,
    required int itemCount,
  }) {
    return kFavoriteMenuPadding * 2 +
        (head ? headExtent : 0) +
        (note ? noteExtent : 0) +
        itemCount * itemExtent +
        (itemCount > 1 ? separatorExtent : 0);
  }

  /// 盘面左边缘：默认与锚点左对齐；右侧越界时翻到锚点左边；两侧都越界则夹住。
  static double horizontalOf({
    required Offset anchor,
    required double screenWidth,
  }) {
    final maxLeft = screenWidth - kFavoriteMenuWidth - screenMargin;
    if (anchor.dx <= maxLeft) return anchor.dx;
    // 右侧放不下：往左翻一整盘宽（锚点是长按落点，翻过去通常落在手指左侧）。
    final flipped = anchor.dx - kFavoriteMenuWidth;
    return flipped < screenMargin ? maxLeft : flipped;
  }

  /// 盘面上边缘：默认与锚点顶对齐；下方放不下时向上翻；仍放不下则夹住。
  static double verticalOf({
    required Offset anchor,
    required double screenHeight,
    required double estimatedHeight,
  }) {
    final maxTop = screenHeight - estimatedHeight - screenMargin;
    if (anchor.dy <= maxTop) return anchor.dy;
    final flipped = anchor.dy - estimatedHeight;
    if (flipped < screenMargin) {
      return maxTop < screenMargin ? screenMargin : maxTop;
    }
    return flipped;
  }
}

/// 自绘的菜单盘面：圆角 16 / padding 6 / `surfaceContainerLowest` / 大阴影。
class _FavoriteMenuSurface extends StatelessWidget {
  const _FavoriteMenuSurface({
    required this.children,
    this.head,
    this.note,
  });

  final List<Widget> children;
  final FavoriteMenuHead? head;
  final String? note;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // 危险项前插分隔线：只在"删除"这类项之前出现（设计稿口径）。
    final rows = <Widget>[];
    for (final child in children) {
      if (child is FavoriteMenuActionRow && child.danger && rows.isNotEmpty) {
        rows.add(const FavoriteMenuSeparator());
      }
      rows.add(child);
    }
    return Material(
      color: scheme.surfaceContainerLowest,
      elevation: 10,
      borderRadius: BorderRadius.circular(kFavoriteMenuRadius),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(kFavoriteMenuPadding),
        child: FavoriteMenuPanel(
          head: head,
          note: note,
          children: rows,
        ),
      ),
    );
  }
}

/// 领域异常 → 用户可读文案。
///
/// 用数据层给的 `message`（它已经区分重名/受保护/冲突/忙等场景），只在
/// `retryable` 时追加"可重试"。`opId` 不进给用户看的句子——它是排查用的
/// 关联标识，写进 SnackBar 只会增加噪音。
///
/// 结构操作的"置忙 + await + 失败提示"统一由 `MainFavoritesPage._runGroupOperation`
/// 负责（那里持有页面状态）；本文件只提供纯展示与文案，避免两套执行器给出
/// 不同的成功判定。
String favoriteGroupErrorText(LocalFavoriteGroupException error) {
  final base = error.message.trim().isEmpty ? '操作未完成' : error.message.trim();
  return error.retryable ? '$base（可重试）' : base;
}

void _showMessage(BuildContext context, String message,
    {OperationFeedbackStatus status = OperationFeedbackStatus.success}) {
  // 收藏 tab 没有 Scaffold，SnackBar 会丢/串到已下载页；统一走 Overlay 轻提示。
  showOperationFeedback(context, message,
      kind: OperationFeedbackKind.localFavorite, status: status);
}

/// 失败提示的公开入口（供本目录内的页面在 `await` 之后调用）。
void showFavoriteGroupMessage(BuildContext context, String message,
        {OperationFeedbackStatus status = OperationFeedbackStatus.success}) =>
    _showMessage(context, message, status: status);

/// 名称输入对话框（分组 / 收藏夹的新建与重命名共用）。
///
/// `title` 是对话框标题、`nameLabel` 是输入框标签，两者分开传：不同调用点对
/// 这个"名字"的称呼不同（分组名 / 收藏夹名），标签写死会与标题打架。
///
/// 返回 trim 后的名字；取消或空名返回 null。重名等校验交给数据层——界面
/// 不做第二套大小写规则，避免两处判定不一致。
Future<String?> showFavoriteGroupNameDialog(
  BuildContext context, {
  required String title,
  required String nameLabel,
  String initialValue = '',
  String confirmLabel = '确定',
}) {
  return showDialog<String>(
    context: context,
    builder: (_) => _FavoriteGroupNameDialog(
      title: title,
      nameLabel: nameLabel,
      initialValue: initialValue,
      confirmLabel: confirmLabel,
    ),
  );
}

/// 新建收藏夹对话框的返回值：名字 + 用户最终选定的归属组。
@immutable
class FavoriteFolderNameResult {
  const FavoriteFolderNameResult({required this.name, required this.groupId});

  final String name;

  /// 用户可能通过「切换」改过归属组；调用方必须按它 `createFolder`。
  final String groupId;
}

/// 「新建收藏夹」专用对话框（设计稿 `new-folder.html`）。
///
/// 与 [showFavoriteGroupNameDialog] 的区别：多了一个**归属区**（「📁 将建在
/// **X** 分组 ＋ 切换」）与重名说明。这两块只对"新建收藏夹"成立，分组的新建/
/// 重命名语义不同，所以**不**塞进通用对话框，也不改它的外观。
///
/// 返回 [FavoriteFolderNameResult]（名字 + 最终归属组）；取消返回 null。
/// 调用方**必须**把 `groupId` 传给 `createFolder`，否则用户的「切换」白点。
Future<FavoriteFolderNameResult?> showFavoriteFolderNameDialog(
  BuildContext context, {
  required String initialGroupId,
  required String groupLabel,

  /// 可切换的组（`groupId` + 显示名）。少于 2 个时「切换」置灰。
  required List<({String groupId, String displayName})> groups,
}) {
  return showDialog<FavoriteFolderNameResult>(
    context: context,
    builder: (_) => _FavoriteFolderNameDialog(
      initialGroupId: initialGroupId,
      groupLabel: groupLabel,
      groups: groups,
    ),
  );
}

/// 「新建」两档弹层里的档位。
enum FavoriteCreateKind {
  /// 新建收藏夹：落到某个分组里（有归属行）。
  folder,

  /// 新建分组：分组自身没有归属（**不画**归属行）。
  group,
}

/// 「新建」两档弹层的返回值：档位 + 名字（收藏夹还带最终归属组）。
@immutable
class FavoriteCreateResult {
  const FavoriteCreateResult({
    required this.kind,
    required this.name,
    this.groupId,
  });

  final FavoriteCreateKind kind;

  /// trim 后的名字。空名在弹层里就被拦住，不会走到这里。
  final String name;

  /// 仅 [FavoriteCreateKind.folder] 有意义：用户可能点「切换」改过归属，
  /// 调用方**必须**按它 `createFolder`，否则那次切换白点。
  final String? groupId;
}

/// 操作区「新建」的**两档**入口（设计稿 BRIEF §4.6：分段控件留给对话框里的
/// 二选一）。形态照 `test/preview/favorite_ops_dart_preview_test.dart` 里已认可
/// 的 Dart 原型 `_ProtoCreateSheet` / `_ProtoSegmented`，逐参数一致：
///
/// - 顶部两档：统一 `AnimatedSegmentedControl`（高 40、两档等宽、实心
///   `primary` 滑块 + 弹簧滑动）；原自研 `.segmented` 的容器色底 / 44 段高 /
///   `primaryContainer` 高亮已在「多档选择器样式统一」（计划 19）中移除；
/// - 档位「收藏夹」：名称输入框 + 归属行（「将建在 X 分组」＋「切换」）+
///   重名说明 + 主按钮「新建收藏夹」；
/// - 档位「分组」：名称输入框 + 重名说明（分组没有归属，**不画**归属行）+
///   主按钮「新建分组」。
///
/// 为什么合成一个弹层而不是"先选档再开两个对话框"：用户原话要的是"一个新建里
/// 两档操作"，两次进退会让人以为第一步只是筛选。字段与主按钮文案随档位变，
/// 用户全程只看到一层。
///
/// 名字与归属的校验仍全部交给数据层（界面不做第二套大小写规则），这里只拦空名。
/// 返回 [FavoriteCreateResult]；取消返回 null。
Future<FavoriteCreateResult?> showFavoriteCreateSheet(
  BuildContext context, {
  required String initialGroupId,

  /// 初始归属组的显示名（快照里查不到时的兜底文案）。
  required String groupLabel,

  /// 可切换的组（`groupId` + 显示名）。少于 2 个时「切换」置灰。
  required List<({String groupId, String displayName})> groups,
}) {
  return showDialog<FavoriteCreateResult>(
    context: context,
    builder: (_) => _FavoriteCreateDialog(
      initialGroupId: initialGroupId,
      groupLabel: groupLabel,
      groups: groups,
    ),
  );
}

/// 「新建」两档弹层：分段控件切「收藏夹 / 分组」，下面的字段随档位变。
class _FavoriteCreateDialog extends StatefulWidget {
  const _FavoriteCreateDialog({
    required this.initialGroupId,
    required this.groupLabel,
    required this.groups,
  });

  final String initialGroupId;
  final String groupLabel;
  final List<({String groupId, String displayName})> groups;

  @override
  State<_FavoriteCreateDialog> createState() => _FavoriteCreateDialogState();
}

class _FavoriteCreateDialogState extends State<_FavoriteCreateDialog> {
  final _controller = TextEditingController();
  late String _groupId = widget.initialGroupId;
  FavoriteCreateKind _kind = FavoriteCreateKind.folder;
  String? _error;
  bool _dismissed = false;

  bool get _creatingFolder => _kind == FavoriteCreateKind.folder;

  String get _currentGroupLabel {
    for (final group in widget.groups) {
      if (group.groupId == _groupId) return group.displayName;
    }
    return widget.groupLabel;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _close([FavoriteCreateResult? value]) {
    if (_dismissed) return;
    _dismissed = true;
    Navigator.of(context).pop(value);
  }

  void _submit() {
    if (_dismissed) return;
    final name = _controller.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '名称不能为空');
      return;
    }
    _close(FavoriteCreateResult(
      kind: _kind,
      name: name,
      // 分组没有归属，明确回 null 而不是把当前组顺手带上。
      groupId: _creatingFolder ? _groupId : null,
    ));
  }

  Future<void> _switchGroup() async {
    final picked = await _showFavoriteGroupPickSheet(
      context,
      groups: widget.groups,
      currentGroupId: _groupId,
    );
    if (picked == null || !mounted) return;
    setState(() => _groupId = picked);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return AlertDialog(
      title: const Text('新建'),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AnimatedSegmentedControl<FavoriteCreateKind>(
              segments: const [
                AnimatedSegment<FavoriteCreateKind>(
                  value: FavoriteCreateKind.folder,
                  label: '收藏夹',
                ),
                AnimatedSegment<FavoriteCreateKind>(
                  value: FavoriteCreateKind.group,
                  label: '分组',
                ),
              ],
              selected: _kind,
              onChanged: (kind) => setState(() {
                _kind = kind;
                // 换档位时清掉上一档留下的"名称不能为空"：它针对的是上一档
                // 那个输入框，留着会让人以为新档位也不让提交。
                //
                // 已知差异（计划 19 §5）：点已选中档不再回调，所以"重复点当前
                // 档"不会再清一次 error；只在新旧档不同时触发，符合统一后的预期。
                _error = null;
              }),
              height: 40,
            ),
            const SizedBox(height: 16),
            // 标签外置（设计稿 `.field__label`），与 `_FavoriteFolderNameDialog` 同口径。
            Text(
              _creatingFolder ? '收藏夹名称' : '分组名称',
              style: theme.textTheme.labelMedium
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _controller,
              autofocus: true,
              maxLength: 60,
              decoration: InputDecoration(
                hintText: _creatingFolder ? '例如：2024 冬 新刊' : '例如：画集收藏',
                isDense: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                errorText: _error,
              ),
              onSubmitted: (_) => _submit(),
            ),
            // 归属行：**始终占位**，只有建收藏夹时才显示内容（231）。
            //
            // 早先是 `if (_creatingFolder) ...[4, _FavoriteOwnerRow(...)]`：两档
            // 内容高度差一整行（约 60 dp）⇒ 切档时弹窗高度**跳变**（用户：
            // 「还要这个弹窗不能因为切换上下高度跳变啊。要固定最大高度」）。
            //
            // 用 `Visibility(maintainSize: true)` 让分组档也保留这一行的尺寸，
            // 两档内容等高 ⇒ `AlertDialog` 高度恒定。不用 `AnimatedSize`：用户要
            // 的是"固定"，不是"平滑变化"。
            //
            // `maintainInteractivity` 保持默认 false：隐藏时点不到「切换」，
            // 与"看不见的东西不该能点"一致。
            const SizedBox(height: 4),
            Visibility(
              visible: _creatingFolder,
              maintainSize: true,
              maintainAnimation: true,
              maintainState: true,
              child: _FavoriteOwnerRow(
                groupLabel: _currentGroupLabel,
                canSwitch: widget.groups.length > 1,
                onSwitch: _switchGroup,
              ),
            ),
            const SizedBox(height: 12),
            // 重名说明按档位换主语：收藏夹重名与分组重名是两套唯一性。
            Text(
              _creatingFolder ? '收藏夹名不能与其它收藏夹重名' : '分组名不能与其它分组重名',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: _close, child: const Text('取消')),
        FilledButton(
          onPressed: _submit,
          child: Text(_creatingFolder ? '新建收藏夹' : '新建分组'),
        ),
      ],
    );
  }
}

/// 归属行（设计稿 `.owner-row`）：「📁 将建在 **X** 分组 ＋ 切换」。
///
/// 两处共用：[_FavoriteFolderNameDialog]（空分组空态的「新建收藏夹」）与
/// [_FavoriteCreateDialog]（「新建」两档弹层的收藏夹档）。共用是必需的——
/// 归属行一旦各自漂移，用户就会看到「同一个应用里两种归属说法」。
class _FavoriteOwnerRow extends StatelessWidget {
  const _FavoriteOwnerRow({
    required this.groupLabel,
    required this.canSwitch,
    required this.onSwitch,
  });

  /// 当前归属组的显示名。
  final String groupLabel;

  /// 少于 2 个组时「切换」置灰（没有第二个组可换）。
  final bool canSwitch;
  final VoidCallback onSwitch;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(Icons.folder_outlined, size: 18, color: scheme.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  const TextSpan(text: '将建在 '),
                  TextSpan(
                    text: groupLabel,
                    // 只改字重，其余从主题派生（裸 TextStyle 会丢 fontFamily，
                    // 中文直接变豆腐块）。
                    style: theme.textTheme.bodyMedium
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  const TextSpan(text: ' 分组'),
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style:
                  theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurface),
            ),
          ),
          TextButton(
            onPressed: canSwitch ? onSwitch : null,
            child: const Text('切换'),
          ),
        ],
      ),
    );
  }
}

/// 归属组的**单选弹窗**（两处归属行的「切换」共用：新建收藏夹对话框、
/// 两档弹层）。
///
/// 形态是 `AlertDialog` 而**不是**底部面板：用户明确要求「点切换分组的时候，
/// 选择器不要这种类型的，使用弹窗类型的」。所以别再改回
/// `showModalBottomSheet` —— 上面那句是需求，不是风格偏好。
///
/// **不用** `GroupTabBar` 的 pick 模式：那会引入永续呼吸动画，让所有碰到这个
/// 对话框的测试都不能再用 `pumpAndSettle`。这里用最简单的单选列表，
/// 无动画、无呼吸，改动面最小。
///
/// 视觉与同文件其它 `AlertDialog` 一致（圆角/padding 全走主题默认）：
/// 圆形单选图标（`radio_button_checked` / `radio_button_unchecked`）+ 组名，
/// 选中即返回该 groupId，取消（点遮罩 / 返回 / 「取消」）返回 null。
Future<String?> _showFavoriteGroupPickSheet(
  BuildContext context, {
  required List<({String groupId, String displayName})> groups,
  required String currentGroupId,
}) {
  return showDialog<String>(
    context: context,
    builder: (dialogContext) {
      final theme = Theme.of(dialogContext);
      final scheme = theme.colorScheme;
      final rows = <Widget>[
        for (final group in groups)
          ListTile(
            minVerticalPadding: 8,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            leading: Icon(
              group.groupId == currentGroupId
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked,
              color: group.groupId == currentGroupId
                  ? scheme.primary
                  : scheme.outline,
            ),
            title: Text(group.displayName),
            // 选中即返回：单选不需要「确定」再确认一次（与底部面板版同语义）。
            onTap: () => Navigator.pop(dialogContext, group.groupId),
          ),
      ];
      return AlertDialog(
        title: const Text('选择分组'),
        // 组多时 `AlertDialog.content` 天然有界（屏幕高 - 上下留白），但**不是**
        // 可滚的：直接塞一列 `ListTile` 会溢出。这里给内容区一个上限再套滚动，
        // 少组时仍按内容收缩（`mainAxisSize: min` + `shrinkWrap`）。
        content: ConstrainedBox(
          // 320 与同文件「新建」弹窗的 content 宽度同一口径。
          constraints: const BoxConstraints(maxWidth: 320, maxHeight: 360),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: rows,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
        ],
      );
    },
  );
}

/// 「新建收藏夹」对话框：标签外置 + 字数计数 + 归属区 + 重名说明。
class _FavoriteFolderNameDialog extends StatefulWidget {
  const _FavoriteFolderNameDialog({
    required this.initialGroupId,
    required this.groupLabel,
    required this.groups,
  });

  final String initialGroupId;
  final String groupLabel;
  final List<({String groupId, String displayName})> groups;

  @override
  State<_FavoriteFolderNameDialog> createState() =>
      _FavoriteFolderNameDialogState();
}

class _FavoriteFolderNameDialogState extends State<_FavoriteFolderNameDialog> {
  final _controller = TextEditingController();
  late String _groupId = widget.initialGroupId;
  String? _error;
  bool _dismissed = false;

  String get _currentGroupLabel {
    for (final group in widget.groups) {
      if (group.groupId == _groupId) return group.displayName;
    }
    return widget.groupLabel;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _close([FavoriteFolderNameResult? value]) {
    if (_dismissed) return;
    _dismissed = true;
    Navigator.of(context).pop(value);
  }

  void _submit() {
    if (_dismissed) return;
    final name = _controller.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '名称不能为空');
      return;
    }
    _close(FavoriteFolderNameResult(name: name, groupId: _groupId));
  }

  /// 「切换」：底部面板列出现有组做单选（面板与两档弹层共用同一实现）。
  Future<void> _switchGroup() async {
    final picked = await _showFavoriteGroupPickSheet(
      context,
      groups: widget.groups,
      currentGroupId: _groupId,
    );
    if (picked == null || !mounted) return;
    setState(() => _groupId = picked);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final canSwitch = widget.groups.length > 1;
    return AlertDialog(
      title: const Text('新建收藏夹'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 标签外置（设计稿 `.field__label`）：不用 `labelText` 内嵌。
          Text(
            '收藏夹名称',
            style: theme.textTheme.labelMedium
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 6),
          TextField(
            controller: _controller,
            autofocus: true,
            maxLength: 60,
            decoration: InputDecoration(
              hintText: '例如：2024 冬 新刊',
              isDense: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              errorText: _error,
            ),
            onSubmitted: (_) => _submit(),
          ),
          // ── 归属区（设计稿 `.owner-row`）──────────────────────────────────
          const SizedBox(height: 4),
          _FavoriteOwnerRow(
            groupLabel: _currentGroupLabel,
            canSwitch: canSwitch,
            onSwitch: _switchGroup,
          ),
          const SizedBox(height: 12),
          // 重名说明：只在"新建收藏夹"这一处成立（分组语义不同，别套错）。
          Text(
            '收藏夹名不能与其它收藏夹重名',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: _close, child: const Text('取消')),
        FilledButton(onPressed: _submit, child: const Text('新建')),
      ],
    );
  }
}

class _FavoriteGroupNameDialog extends StatefulWidget {
  const _FavoriteGroupNameDialog({
    required this.title,
    required this.nameLabel,
    required this.initialValue,
    required this.confirmLabel,
  });

  final String title;

  /// 输入框标签。称呼随场景变化（分组名 / 收藏夹名），所以由调用方给。
  final String nameLabel;
  final String initialValue;
  final String confirmLabel;

  @override
  State<_FavoriteGroupNameDialog> createState() =>
      _FavoriteGroupNameDialogState();
}

class _FavoriteGroupNameDialogState extends State<_FavoriteGroupNameDialog> {
  late final TextEditingController _controller;
  String? _error;
  bool _dismissed = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialValue);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _close([String? value]) {
    if (_dismissed) return;
    _dismissed = true;
    Navigator.of(context).pop(value);
  }

  void _submit() {
    if (_dismissed) return;
    final name = _controller.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '名称不能为空');
      return;
    }
    _close(name);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        maxLength: 60,
        decoration: InputDecoration(
          labelText: widget.nameLabel,
          border: const OutlineInputBorder(),
          errorText: _error,
        ),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: _close,
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}

/// 「移动到 / 复制到」的目标组选择器。
///
/// 列出**全部组**（不隐藏非当前组），并在每个组下面标出该组已有多少个收藏夹，
/// 让用户在选择时就知道目标组是空的还是有内容。返回目标 groupId。
Future<String?> showFavoriteGroupTargetPicker(
  BuildContext context, {
  required List<({String groupId, String displayName, bool isDefault})> groups,
  required String title,
  String? excludeGroupId,
  String? currentGroupId,
}) {
  return showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (sheetContext) {
      final candidates = [
        for (final group in groups)
          if (group.groupId != excludeGroupId) group,
      ];
      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child:
                    Text(title, style: Theme.of(context).textTheme.titleMedium),
              ),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final group in candidates)
                    ListTile(
                      leading: Icon(
                        group.isDefault
                            ? Icons.star_rounded
                            : Icons.folder_special_outlined,
                      ),
                      title: Text(group.displayName),
                      subtitle: group.isDefault ? const Text('默认组') : null,
                      trailing: group.groupId == currentGroupId
                          ? const Icon(Icons.check)
                          : null,
                      onTap: () => Navigator.pop(sheetContext, group.groupId),
                    ),
                  if (candidates.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(20),
                      child: Text('没有其它分组可选'),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      );
    },
  );
}

/// 从全库挑选收藏夹（用于空组的「移入收藏夹」、以及跨组批量选择的补充入口）。
///
/// 按组分组展示，**所有夹都可达**，不会因为当前组而隐藏其它组的夹。
/// 返回选中的逻辑夹名列表；取消返回 null。
Future<List<String>?> showFavoriteFolderPicker(
  BuildContext context, {
  required List<
          ({
            String groupId,
            String displayName,
            bool isDefault,
            List<({String folderName, int count})> folders,
          })>
      groups,
  String title = '选择收藏夹',
  Set<String> initiallySelected = const {},
  bool allowMultiple = true,
}) {
  final selected = <String>{...initiallySelected};
  return showDialog<List<String>>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (context, setLocalState) {
        final total = groups.fold<int>(0, (sum, g) => sum + g.folders.length);
        return AlertDialog(
          title: Text(title),
          content: SizedBox(
            width: 420,
            child: total == 0
                ? const Text('还没有任何收藏夹')
                : ListView(
                    shrinkWrap: true,
                    children: [
                      for (final group in groups) ...[
                        if (group.folders.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(4, 8, 4, 4),
                            child: Text(
                              group.displayName +
                                  (group.isDefault ? '（默认组）' : ''),
                              style: Theme.of(context).textTheme.labelLarge,
                            ),
                          ),
                        for (final folder in group.folders)
                          CheckboxListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            title: Text(folder.folderName),
                            subtitle: Text('${folder.count} 部漫画'),
                            value: selected.contains(folder.folderName),
                            onChanged: (value) {
                              setLocalState(() {
                                if (value == true) {
                                  if (allowMultiple) {
                                    selected.add(folder.folderName);
                                  } else {
                                    selected
                                      ..clear()
                                      ..add(folder.folderName);
                                  }
                                } else {
                                  selected.remove(folder.folderName);
                                }
                              });
                            },
                          ),
                      ],
                    ],
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: selected.isEmpty
                  ? null
                  : () => Navigator.pop(
                      dialogContext, selected.toList(growable: false)),
              child: Text('确定（${selected.length}）'),
            ),
          ],
        );
      },
    ),
  );
}

/// 删除分组的确认框。
///
/// 文案必须说清两件事，否则用户会以为漫画被删：
/// 1. 组内收藏夹会**迁回默认组**；
/// 2. 收藏夹里的**漫画保留**。
Future<bool> confirmDeleteFavoriteGroup(
  BuildContext context, {
  required String displayName,
  required int folderCount,
  required String defaultGroupName,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text('删除分组「$displayName」'),
      content: Text(
        folderCount == 0
            ? '这个分组没有收藏夹，删除后不可恢复。'
            : '这个分组里的 $folderCount 个收藏夹会迁回「$defaultGroupName」，'
                '收藏夹里的漫画不会被删除。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: const Text('取消'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: Theme.of(context).colorScheme.error,
            foregroundColor: Theme.of(context).colorScheme.onError,
          ),
          onPressed: () => Navigator.pop(dialogContext, true),
          child: const Text('删除分组'),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}

/// 收藏夹结构操作（移动/复制/删除/重命名）进行中的进度条。
///
/// `canCancel` 为 true 时点取消会请求取消；一旦数据层已 prepare，按钮改为关闭进度层，
/// 操作 Future 仍由调用方持有并继续等待完成。
class FavoriteGroupProgressDialog extends StatefulWidget {
  const FavoriteGroupProgressDialog({
    super.key,
    required this.title,
    required this.progress,
    required this.canCancel,
    required this.onCancel,
    required this.onContinueInBackground,
    required this.statusText,
  });

  final String title;

  /// 0..1，null 表示不确定进度。
  final double? progress;
  final bool canCancel;
  final VoidCallback onCancel;
  final VoidCallback onContinueInBackground;
  final String statusText;

  @override
  State<FavoriteGroupProgressDialog> createState() =>
      _FavoriteGroupProgressDialogState();
}

class _FavoriteGroupProgressDialogState
    extends State<FavoriteGroupProgressDialog> {
  @override
  Widget build(BuildContext context) {
    return PopScope(
      // 取消只能在 prepare 前生效；之后离开对话框不代表取消。
      canPop: false,
      child: AlertDialog(
        title: Text(widget.title),
        content: SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LinearProgressIndicator(value: widget.progress),
              const SizedBox(height: 12),
              Text(widget.statusText),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: widget.canCancel
                ? widget.onCancel
                : widget.onContinueInBackground,
            child: Text(widget.canCancel ? '取消' : '继续在后台'),
          ),
        ],
      ),
    );
  }
}
