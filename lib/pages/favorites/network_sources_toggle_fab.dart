/// 收藏页「网络」源区的**展开/折叠悬浮按钮**（81 号计划）。
///
/// ## 它干什么
///
/// 收藏页顶部的「网络」源区是固定两列栅格；自定源导入后源会变多、栅格放不下。
/// 这颗按钮把源区**放大到铺满中间可滚区域**（展开态），再点一次恢复（折叠态）。
/// 展开态里源列表可长按拖动排序，顺序写回 `pageOrder['favorites']`。
///
/// ## 为什么单独成文件
///
/// `main_favorites_page.dart` 已有 3600 行；新增 UI 一律另起文件（同
/// `local_library_illust_switcher.dart` 的理由）。本控件只负责"长什么样 +
/// 透明度"，**展开状态由页面持有**（它还要联动操作区置灰与 sliver 跳过）。
///
/// ## 风格对齐
///
/// 参照已下载页 `IllustViewSwitcherFab`：圆形 56、`SafeArea` + `Padding`、
/// 常态半透明 / 按住与展开态不透明（120 ms 过渡）、`Tooltip`、`TapRegion`
/// → 展开态点外部**先退出展开态**（不是"点外部收起自己的选项"）。
///
/// ## 落点：为什么不走 `Scaffold.floatingActionButton` 槽位
///
/// 收藏页的根不是 `Scaffold`：`build` 返回 `PopScope → LayoutBuilder → Stack`
/// （`main_favorites_page.dart:2908` 起），Stack 里依次是内容区、抽屉、顶栏。
/// 抽屉用 `ClipRect + IgnorePointer + AnimatedOpacity + AnimatedSlide` 收起，
/// 因此**不能**把按钮塞进抽屉子树（收起时会连按钮一起滑走/变透明）。
///
/// 做法：在同一个 `Stack` 里追加一层 `Positioned` + [networkSourcesToggleFabKey]。
/// 本控件**收缩包裹**（`SafeArea` → `Padding` → `AnimatedOpacity` → `SizedBox(56)`），
/// 外面由页面包 `Align(alignment: Alignment.bottomRight)` 定左右与底部；
/// 展开态时那颗 `Positioned` 要 `IgnorePointer`（它与铺满的源列表重叠），
/// 详见页面里 `_networkSourcesControl` 的注释。
///
/// ## 落点数值的依据（用户原话 → 实测）
///
/// 用户："那个位置可以往上面一些，大概是那个长按的收藏按钮在以这个按钮的高度
/// 往上的 1/3。"
///
/// 参照物是**详情页收藏栏**（`lib/pages/online_comic/` 的底部操作行）：那颗按钮
/// 是 44 dp 的圆形，垂直中心距屏底 `safeAreaBottom + 56 / 2 = safeAreaBottom + 28`。
/// "以这个按钮的高度往上的 1/3" = 再往上抬 `56 / 3 ≈ 18.67`。
///
/// 换成**收藏页**的布局（这里没有详情页那条操作栏，屏底就是导航区）：
/// 收藏页现存的最低常驻元素是抽屉底边 = 屏幕底；按同一条相对关系，本按钮
/// 垂直中心距屏底同样是 `safeAreaBottom + 28 + 18.67`。按钮高 56，所以**底边**
/// 距屏底 = `safeAreaBottom + 28 + 18.67 - 28 = safeAreaBottom + 18.67`，
/// 取整 [networkSourcesToggleFabBottomInset] = 20（右下角）：
///
/// - 安全区（含底部手势条/导航栏）之外再留 20 dp；
/// - 由于抽屉流末尾已有 16 dp 的底边内边距，按钮压住的是"末项下方那段空白"，
///   不是任何一项目标的文字或图标（见页面里 `_kNetworkSourcesListBottomPadding`）。
///
/// ⚠️ 这里**不**用 `kFloatingActionButtonMargin`（16）那一套：本控件不在 Scaffold
/// 槽位里，没有谁是"平台自带的 16"，写进常量只会让换算多一层看不出依据的加法。
library;

import 'package:flutter/material.dart';

import 'package:picakeep/tools/translations.dart';

/// 按钮直径（与 Material 常规 FAB / 已下载页切换按钮一致，触控区域达标）。
const double networkSourcesToggleFabSize = 56;

/// 常态（折叠态、手指没按住）的透明度：沿用已下载页同一口径 0.5。
const double networkSourcesToggleFabIdleOpacity = 0.5;

/// 透明度过渡时长：与已下载页 `illustViewSwitcherOpacityDuration` 同为 120 ms。
///
/// 120 比 Material 默认 200 短：起作用的是"手指按下/状态切换"，拖太久会显得"粘"。
const Duration networkSourcesToggleFabOpacityDuration =
    Duration(milliseconds: 120);

/// 按钮**底边**距安全区下沿的距离（dp）。推导见文件头"落点数值的依据"。
const double networkSourcesToggleFabBottomInset = 20;

/// 按钮距屏幕右侧的距离（dp）。与已下载页 `illustViewSwitcherEdgeInset` 同值，
/// 保持两页悬浮按钮的右下角观感一致。
const double networkSourcesToggleFabEdgeInset = 16;

/// 按钮的 Key（页面布局用例与交互用例都按它定位）。
const Key networkSourcesToggleFabKey = Key('network-sources-toggle-fab');

/// 收藏页「网络」源区的展开/折叠悬浮按钮。
///
/// 状态由父页面持有（[expanded] + [onToggle]），本控件只管按钮本身。
///
/// ⚠️ **必须保持收缩包裹**：外层的 `Align` 负责把 56×56 摆到右下角；
/// 若本控件自己撑满，`Align` 就失去意义（与已下载页那条"不要套
/// `SizedBox.expand`"的约束是同一件事）。
class NetworkSourcesToggleFab extends StatefulWidget {
  const NetworkSourcesToggleFab({
    super.key,
    required this.expanded,
    required this.onToggle,
  });

  /// 源区此刻是否处于展开态（按钮图标与透明度都据此变化）。
  final bool expanded;

  /// 点击按钮。父页面负责翻转 `expanded` 并重排布局。
  final VoidCallback onToggle;

  @override
  State<NetworkSourcesToggleFab> createState() =>
      _NetworkSourcesToggleFabState();
}

class _NetworkSourcesToggleFabState extends State<NetworkSourcesToggleFab> {
  /// 手指是否正按在按钮上。
  ///
  /// 用 `Listener` 而不是 `InkWell.onHighlightChanged`：后者要等水波纹扩散、
  /// 触发时机比指针落下晚一帧，而这里要的正是**指针落下/抬起**本身（与已下载
  /// 页同一取舍）。
  bool _pressed = false;

  /// 透明度三条规则合成在一处（照抄已下载页 `_opacity`）：
  /// 1. 展开态 → 1.0（展开后按钮仍然要能看见"怎么收回去"）；
  /// 2. 按住 → 1.0（手指按住就是焦点）；
  /// 3. 其余 → [networkSourcesToggleFabIdleOpacity]（常态 0.5）。
  double get _opacity => (widget.expanded || _pressed)
      ? 1.0
      : networkSourcesToggleFabIdleOpacity;

  void _setPressed(bool value) {
    if (_pressed == value) return;
    setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.only(
          right: networkSourcesToggleFabEdgeInset,
          bottom: networkSourcesToggleFabBottomInset,
        ),
        child: AnimatedOpacity(
          opacity: _opacity,
          duration: networkSourcesToggleFabOpacityDuration,
          child: SizedBox(
            width: networkSourcesToggleFabSize,
            height: networkSourcesToggleFabSize,
            child: Listener(
              onPointerDown: (_) => _setPressed(true),
              onPointerUp: (_) => _setPressed(false),
              onPointerCancel: (_) => _setPressed(false),
              child: Material(
                // 展开态用 primaryContainer（"正在放大那块"的强调），折叠态用
                // surfaceContainerHighest（与抽屉底色同一层，安静地待着）。
                color: widget.expanded
                    ? theme.colorScheme.primaryContainer
                    : theme.colorScheme.surfaceContainerHighest,
                shape: const CircleBorder(),
                elevation: 6,
                clipBehavior: Clip.antiAlias,
                child: Tooltip(
                  message: widget.expanded ? '收起网络源'.tl : '展开网络源'.tl,
                  child: InkWell(
                    key: networkSourcesToggleFabKey,
                    onTap: widget.onToggle,
                    customBorder: const CircleBorder(),
                    child: Icon(
                      widget.expanded
                          ? Icons.unfold_less
                          : Icons.unfold_more,
                      size: 26,
                      color: widget.expanded
                          ? theme.colorScheme.onPrimaryContainer
                          : theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
