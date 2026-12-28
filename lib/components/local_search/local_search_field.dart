import 'package:flutter/material.dart';

import 'local_search_controller.dart';
import 'local_search_suggestion.dart';

/// 本地搜索框（`LocalSearchPage` 与已下载页共用）。
///
/// TextField + 建议下拉浮层：
/// - [LocalSearchTriggerMode.submit]：输入只刷新建议，回车才触发搜索；
/// - [LocalSearchTriggerMode.debounce]：输入后等待 `controller.debounceDuration`
///   （默认 280ms）自动触发搜索。
///
/// 浮层用 [OverlayPortal] 挂在页面 Overlay 上，因此可以放进 AppBar 标题里而
/// 不会被 AppBar 的高度裁剪；建议列表相对输入框左缘右移 12–24dp（给左侧
/// 封面/chips 留空间），宽度同步收窄，右缘与输入框对齐、不溢出屏幕；最大高度
/// 由 [maxSuggestionHeight] 限制，内容少时按内容收缩。
class LocalSearchField extends StatefulWidget {
  const LocalSearchField({
    super.key,
    required this.controller,
    this.hintText,
    this.autofocus = false,
    this.focusNode,
    this.onChanged,
    this.onSuggestionTap,
    this.maxSuggestionHeight = 480,
    this.showSearchIcon = true,
    this.showClearButton = false,
  });

  /// 共享搜索控制器（关键词 / 别名 / 建议 / 触发模式）。
  final LocalSearchController controller;

  final String? hintText;
  final bool autofocus;

  /// 外部焦点节点（页面需要主动聚焦时传入）。
  final FocusNode? focusNode;

  /// 文本变化回调：页面用于立即重置旧搜索结果；建议刷新由控制器负责。
  final ValueChanged<String>? onChanged;

  /// 点击建议条目；不传时只把建议文本填回输入框，不自动搜索。
  final ValueChanged<LocalSearchSuggestion>? onSuggestionTap;

  /// 建议浮层最大高度。
  final double maxSuggestionHeight;

  /// 是否显示前置搜索图标。
  final bool showSearchIcon;

  /// 是否显示输入框内的清空按钮（本地搜索页用 AppBar 的单独按钮，默认关闭）。
  final bool showClearButton;

  @override
  State<LocalSearchField> createState() => _LocalSearchFieldState();
}

class _LocalSearchFieldState extends State<LocalSearchField> {
  /// 建议浮层的最小/最大水平内边距：左移会让面板压住左侧封面/chips
  /// （用户 2026-12-02 真机反馈），按父宽的 6% 右移并夹在 12–24 之间。
  static const double _minHorizontalInset = 12;
  static const double _maxHorizontalInset = 24;

  final LayerLink _link = LayerLink();
  final OverlayPortalController _overlay = OverlayPortalController();

  /// 外部未传 [FocusNode] 时自己持有一个，才能监听焦点变化控制浮层显隐。
  FocusNode? _ownedFocusNode;

  FocusNode get _effectiveFocusNode =>
      widget.focusNode ?? (_ownedFocusNode ??= FocusNode());

  LocalSearchController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_syncSuggestionOverlay);
    _effectiveFocusNode.addListener(_syncSuggestionOverlay);
    // 初始就可能有建议（例如页面预先 setText 后再挂载输入框）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncSuggestionOverlay();
    });
  }

  @override
  void didUpdateWidget(covariant LocalSearchField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_syncSuggestionOverlay);
      widget.controller.addListener(_syncSuggestionOverlay);
      _syncSuggestionOverlay();
    }
    if (oldWidget.focusNode != widget.focusNode) {
      final oldFocus = oldWidget.focusNode ?? _ownedFocusNode;
      oldFocus?.removeListener(_syncSuggestionOverlay);
      _effectiveFocusNode.addListener(_syncSuggestionOverlay);
      // 这里在 build 阶段，不能 setState；只同步浮层显隐。
      _applySuggestionOverlayVisibility();
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_syncSuggestionOverlay);
    final focus = widget.focusNode ?? _ownedFocusNode;
    focus?.removeListener(_syncSuggestionOverlay);
    _ownedFocusNode?.dispose();
    super.dispose();
  }

  /// 建议浮层显隐：只在「有建议 + 输入框有焦点」时显示。
  ///
  /// 收敛到这两个条件后，debounce 搜索（输入停顿 280ms）不再清空建议，
  /// 面板就能持续可见；提交搜索会 unfocus，浮层随之隐藏。
  void _syncSuggestionOverlay() {
    if (!mounted) return;
    _applySuggestionOverlayVisibility();
    // 清空按钮 / 文本变化依赖重建；建议内容本身由 OverlayPortal 子级读取。
    setState(() {});
  }

  void _applySuggestionOverlayVisibility() {
    final shouldShow =
        _controller.suggestions.isNotEmpty && _effectiveFocusNode.hasFocus;
    if (shouldShow && !_overlay.isShowing) {
      _overlay.show();
    } else if (!shouldShow && _overlay.isShowing) {
      _overlay.hide();
    }
  }

  void _handleChanged(String value) {
    // 建议即时刷新（两种触发模式一致）；debounce 模式再排一次搜索。
    _controller.updateSuggestions(value);
    widget.onChanged?.call(value);
    if (_controller.triggerMode == LocalSearchTriggerMode.debounce) {
      _controller.search();
    }
  }

  void _handleSubmitted(String value) {
    FocusScope.of(context).unfocus();
    // 传显式 keyword：debounce 模式下车回要立即搜索，不能被合并窗口拖住。
    _controller.search(keyword: value);
  }

  void _handleSuggestionTap(LocalSearchSuggestion suggestion) {
    FocusScope.of(context).unfocus();
    _controller.clearSuggestions();
    final handler = widget.onSuggestionTap;
    if (handler != null) {
      handler(suggestion);
      return;
    }
    _controller.setText(suggestion.preferredText);
    _controller.search(keyword: suggestion.preferredText);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        // AppBar 标题会给出有限宽度；兜底 320 只用于极端的无约束场景。
        final width =
            constraints.maxWidth.isFinite ? constraints.maxWidth : 320.0;
        // 浮层整体右移，给左侧封面/chips 留出空间；宽度同步收窄，右边缘
        // 与输入框保持一致，避免窄屏下溢出屏幕右侧。
        final horizontalInset = (width * 0.06)
            .clamp(_minHorizontalInset, _maxHorizontalInset)
            .toDouble();
        final panelWidth =
            (width - horizontalInset).clamp(1.0, width).toDouble();
        return OverlayPortal(
          controller: _overlay,
          overlayChildBuilder: (overlayContext) {
            final theme = Theme.of(overlayContext);
            return CompositedTransformFollower(
              link: _link,
              showWhenUnlinked: false,
              targetAnchor: Alignment.bottomLeft,
              followerAnchor: Alignment.topLeft,
              // 第二批真机反馈：宽度保持「输入宽 − 基准内边距」不变，整体右移
        // 基准值的 50%（左内边距 ×1.5、右缘超出输入框右缘 0.5×基准 ≤12dp）。
        offset: Offset(horizontalInset * 1.5, 4),
              // Overlay 会以整屏 tight 约束布局浮层子级；直接放 SizedBox 会
              // 被撑到整屏宽（右溢出）。Align 让 SizedBox 按自身宽度落位。
              child: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: panelWidth,
                  // 建议条目在输入框的 TapRegion 之外；不包一层的话，桌面端
                  // 点击建议会被当作「点击外部」先 unfocus，导致浮层提前关闭。
                  child: TextFieldTapRegion(
                    child: Material(
                      elevation: 8,
                      color: theme.colorScheme.surfaceContainer,
                      borderRadius: BorderRadius.circular(12),
                      clipBehavior: Clip.antiAlias,
                      child: LocalSearchSuggestionList(
                        items: _controller.suggestions,
                        onTap: _handleSuggestionTap,
                        onClose: _controller.clearSuggestions,
                        maxHeight: widget.maxSuggestionHeight,
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
          child: CompositedTransformTarget(
            link: _link,
            child: TextField(
              controller: _controller.textController,
              focusNode: _effectiveFocusNode,
              autofocus: widget.autofocus,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: widget.hintText,
                border: InputBorder.none,
                prefixIcon:
                    widget.showSearchIcon ? const Icon(Icons.search) : null,
                suffixIcon: widget.showClearButton
                    ? ValueListenableBuilder<TextEditingValue>(
                        valueListenable: _controller.textController,
                        builder: (context, value, _) {
                          if (value.text.isEmpty) {
                            return const SizedBox.shrink();
                          }
                          return IconButton(
                            tooltip: '清空搜索',
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              _controller.textController.clear();
                              _controller.clearSuggestions();
                              widget.onChanged?.call('');
                              if (_controller.triggerMode ==
                                  LocalSearchTriggerMode.debounce) {
                                _controller.search();
                              }
                            },
                          );
                        },
                      )
                    : null,
              ),
              onChanged: _handleChanged,
              onSubmitted: _handleSubmitted,
            ),
          ),
        );
      },
    );
  }
}
