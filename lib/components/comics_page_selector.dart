/// 漫画列表的通用页控件（032 · P1）。
///
/// ## 职责边界
///
/// 本组件**只负责渲染与回调**：不持有页码、不缓存条目、不读写 `appdata`。
/// 「第几页 / 有没有下一页 / 缓存里有没有这页」全部归页面自己的状态机
/// （搜索结果页的 `_rawPages` / `_pageOffsets` 一律原位保留）。
///
/// 这样切分的理由：各页的取数路径差异极大（搜索有查询会话与 cursor 链、收藏是
/// 纯页码、探索是 opaque token），把它们统一进组件就等于把三条已验证的竞态保护
/// 重新写一遍。展示件统一、数据源各自管理是最小风险面。
///
/// ## 视觉契约
///
/// 数值与结构照抄搜索结果页 `_buildPageControls`（重构前 `:964-995`）：
/// `Wrap(spacing: 8)`、两个 `IconButton`（tooltip `上一页`/`下一页`，
/// `minWidth/minHeight: 48`）、文本 `第 N 页` / `N / M 页`、
/// `maxPage != null && supportsRandomAccess` 时追加 `跳页` 的 `TextButton`；
/// `side == true` 时套 `SafeArea(top: false)` + `SingleChildScrollView`。
///
/// 这些数值被 round19 的无障碍矩阵用例直接断言（按钮不小于 48dp），
/// 改动即视为回归。
library;

import 'package:flutter/material.dart';

/// 无状态页控件。
///
/// 三个回调都可空：为 `null` 时对应按钮渲染为禁用态（`onPressed == null`），
/// 而不是隐藏——隐藏会让工具栏在不同源之间跳位置。
class ComicsPageSelector extends StatelessWidget {
  const ComicsPageSelector({
    super.key,
    required this.currentPage,
    required this.maxPage,
    this.supportsRandomAccess = false,
    this.loading = false,
    this.side = false,
    this.onPrevious,
    this.onNext,
    this.onJump,
  });

  /// 当前页（1 基）。
  final int currentPage;

  /// 已知总页数。`null` 表示**未知**（例如 EH 的 cursor 链），不是「只有一页」。
  final int? maxPage;

  /// 源是否支持任意跳页。为 `false` 时不渲染 `跳页`，也不显示总页数语义。
  final bool supportsRandomAccess;

  /// 正在加载：前后页与跳页全部禁用，避免连击叠开请求。
  final bool loading;

  /// 侧栏形态：套一层可滚动的窄栏布局，供右侧 72dp 栏使用。
  final bool side;

  final VoidCallback? onPrevious;
  final VoidCallback? onNext;

  /// 跳页回调。弹窗校验由本组件负责，合法页码只会回调一次。
  final ValueChanged<int>? onJump;

  Future<void> _showJumpDialog(BuildContext context) async {
    final limit = maxPage;
    // 按钮只在 `maxPage != null` 时渲染；这里再显式空判一次，
    // 取代重构前 `p <= _maxPage!` 的强解包（行为不变）。
    if (limit == null) return;
    var pageText = '';
    final page = await showDialog<int>(
        context: context,
        builder: (context) => AlertDialog(
                title: const Text('跳到页码'),
                content: TextField(
                    onChanged: (value) => pageText = value,
                    keyboardType: TextInputType.number),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('取消')),
                  FilledButton(
                      onPressed: () {
                        final p = int.tryParse(pageText);
                        if (p != null && p >= 1 && p <= limit) {
                          Navigator.pop(context, p);
                        }
                      },
                      child: const Text('确认'))
                ]));
    if (page != null) onJump?.call(page);
  }

  @override
  Widget build(BuildContext context) {
    final max = maxPage;
    final canGoPrevious = !loading && currentPage > 1 && onPrevious != null;
    final canGoNext =
        !loading && (max == null || currentPage < max) && onNext != null;
    final controls = Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        children: [
          IconButton(
              tooltip: '上一页',
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              onPressed: canGoPrevious ? onPrevious : null,
              icon: const Icon(Icons.chevron_left)),
          Text(max == null ? '第 $currentPage 页' : '$currentPage / $max 页'),
          if (max != null && supportsRandomAccess)
            TextButton(
                onPressed: !loading && onJump != null
                    ? () => _showJumpDialog(context)
                    : null,
                child: const Text('跳页')),
          IconButton(
              tooltip: '下一页',
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              onPressed: canGoNext ? onNext : null,
              icon: const Icon(Icons.chevron_right))
        ]);
    return SafeArea(
        top: false,
        child: side
            ? SingleChildScrollView(
                padding: const EdgeInsets.only(bottom: 16), child: controls)
            : controls);
  }
}
