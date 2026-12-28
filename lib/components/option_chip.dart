import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// venera 形态的选项 chip。
///
/// 对齐 venera `lib/components/select.dart` 的 `OptionChip`：**不是** Material
/// `ChoiceChip` —— 后者是胶囊形、高度由 `MaterialTapTargetSize` 撑到 48、字号
/// 跟随 label 样式放大，与 venera 并排时明显更「胖」。这里的几何全部按 venera：
///
/// | 项 | 值 |
/// |---|---|
/// | 圆角 | 8（不是胶囊） |
/// | 内边距 | `horizontal: 16, vertical: 6` |
/// | 未选中 | `surface` 底色 + `outline` 边框 |
/// | 选中 | `secondaryContainer` 底色 + 同色边框 |
/// | 文字 | 默认 `bodyMedium`，**不放大** |
///
/// ## 为什么还要一层 48dp 的点击区
///
/// venera 的 `vertical: 6` 只有约 34dp 高，达不到本项目无障碍扫描要求的 48dp
/// 最小点击区。所以**装饰画在 48dp 的容器上、chip 本体垂直居中**：视觉高度仍是
/// 34dp（与 venera 一致），可点区域却是 48dp。
///
/// ## 为什么显式给 Semantics
///
/// Material 的 chip 自带 `button` + `selected` 语义；自绘组件不给的话，读屏只会
/// 念出一个文本，用户无法知道「当前选中的是哪个」。`onTap` 也一并交给
/// `Semantics`，保证读屏的点击动作能走到同一个回调。
///
/// ## 键盘焦点
///
/// 内部包一层 [FocusableActionDetector]：回车 / 空格与点击等价，焦点环画在边框上
/// （不参与布局，所以不会把 chip 撑大）。搜索结果页的「搜索选项」弹窗与在线搜索
/// 页的源列表都用这一个类，保证 Tab 顺序与点击顺序一致。
class OptionChip extends StatefulWidget {
  const OptionChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.tooltip,
    this.leading,
    this.autofocus = false,
  });

  /// 显示文本。传 `String` 而不是 `Widget`：venera 的 `OptionChip` 就是纯文本，
  /// 换成 Widget 会让「同一组 chip 的字号是否一致」失去类型层面的保证。
  final String label;
  final bool selected;
  final VoidCallback onTap;

  /// 长按提示（可选）。Material chip 的 `tooltip` 在自绘组件里要自己接。
  final String? tooltip;

  /// 文本前的图标（可选），用于「打开漫画/作者页」这类带图标的入口。
  final Widget? leading;

  /// 是否自动获得焦点（一组里的第一个可选项常用）。
  final bool autofocus;

  /// 可点区域的最小高度（本项目无障碍下限）。
  static const double minTapTargetHeight = 48;

  @override
  State<OptionChip> createState() => _OptionChipState();
}

class _OptionChipState extends State<OptionChip> {
  bool _focused = false;
  late final FocusNode _focusNode = FocusNode(debugLabel: 'OptionChip');

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textStyle = Theme.of(context).textTheme.bodyMedium;
    final selected = widget.selected;

    final chip = AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeInOut,
      decoration: BoxDecoration(
        color: selected ? colorScheme.secondaryContainer : colorScheme.surface,
        // 焦点环优先于普通边框：键盘用户必须能看出「现在在哪一颗上」。
        border: Border.all(
            width: _focused ? 2 : 1,
            color: _focused
                ? colorScheme.primary
                : selected
                    ? colorScheme.secondaryContainer
                    : colorScheme.outline),
        borderRadius: BorderRadius.circular(_radius),
      ),
      child: Material(
        // 必须是透明：底色由上面的 BoxDecoration 画，Material 再铺一层会把
        // 选中态盖掉（venera 同一写法）。
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(_radius),
          onTap: widget.onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(
                horizontal: _horizontalPadding, vertical: _verticalPadding),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.leading != null) ...[
                  IconTheme.merge(
                    data: IconThemeData(
                        size: 16,
                        color: selected
                            ? colorScheme.onSecondaryContainer
                            : colorScheme.onSurfaceVariant),
                    child: widget.leading!,
                  ),
                  const SizedBox(width: 6),
                ],
                Flexible(
                  child: Text(
                    widget.label,
                    style: (textStyle ?? const TextStyle()).copyWith(
                      color: selected
                          ? colorScheme.onSecondaryContainer
                          : colorScheme.onSurface,
                    ),
                    // chip 里长名字（如「打开漫画: 某源  123456」）折行会把整排
                    // 撑高，与 venera 一样保持单行。
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    // 只在**垂直**方向撑到 48：chip 本体的宽度由内容决定（venera 也是），
    // 用 `Align` 会在无界父级下把宽度撑满整行（实测 `Align(centerLeft)` +
    // `ConstrainedBox` 在 `Center` 里拿到 800×600）。
    Widget result = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: OptionChip.minTapTargetHeight),
      child: Center(widthFactor: 1, heightFactor: 1, child: chip),
    );
    if (widget.tooltip != null) {
      result = Tooltip(message: widget.tooltip!, child: result);
    }
    // 语义外层包住整个焦点树：`Focus` 自己会产生一个语义节点（即使
    // includeFocusSemantics: false，`MouseRegion` 那一层也还在），把 Semantics
    // 放在它里面会让读屏拿到「有 label 但不可聚焦」的节点。包在外面并合并子节点，
    // 读屏与 `getSemantics(OptionChip)` 拿到的都是同一个节点：
    // 可点 + 可聚焦 + 带 label。
    return Semantics(
      button: true,
      selected: selected,
      label: widget.label,
      onTap: widget.onTap,
      // 读屏 / 键盘的「聚焦」动作：`SemanticsAction.focus` 只有在显式给了
      // `onFocus` 时才会挂上（读屏靠它把焦点移到这颗 chip 上）。
      onFocus: _focusNode.canRequestFocus
          ? () => _focusNode.requestFocus()
          : null,
      // `focused` / `focusable` 由这里显式声明：内层 `Focus` 的焦点语义被
      // `includeFocusSemantics: false` 关掉了（否则树里会多出一个「有 focus
      // 但没有 label」的空节点，读屏读到一半、键盘走到另一半）。
      focused: _focusNode.hasFocus,
      focusable: true,
      container: true,
      child: MergeSemantics(
        child: FocusableActionDetector(
          // 显式给 `FocusNode`：自建节点在部分布局下不会被标记为可聚焦，
          // 语义里就只剩 tap 没有 focus。
          focusNode: _focusNode,
          autofocus: widget.autofocus,
          mouseCursor: SystemMouseCursors.click,
          // 焦点语义由外层 Semantics 统一声明，Focus 不再重复产出。
          includeFocusSemantics: false,
          // 回车 / 空格等同点击：`ActivateIntent` 是 Material 按钮族的统一入口，
          // 桌面与读屏都走它。
          actions: <Type, Action<Intent>>{
            ActivateIntent: CallbackAction<ActivateIntent>(
                onInvoke: (_) {
              widget.onTap();
              return null;
            }),
          },
          shortcuts: const <ShortcutActivator, Intent>{
            SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
            SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
          },
          onShowFocusHighlight: (value) {
            if (_focused == value) return;
            setState(() => _focused = value);
          },
          // 文字与图标不再各报一次：读屏只念「一个可选中的按钮」。
          child: ExcludeSemantics(child: result),
        ),
      ),
    );
  }
}

/// 圆角（venera 原值；不是胶囊）。
const double _radius = 8;

/// chip 本体的水平内边距（venera 原值）。
const double _horizontalPadding = 16;

/// chip 本体的垂直内边距（venera 原值）。
const double _verticalPadding = 6;
