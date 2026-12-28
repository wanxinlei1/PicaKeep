/// 整页分步引导的通用壳。
///
/// ## 为什么要有这个组件
///
/// 「下载目录选择引导」（71 号）与「venera 导入指引」（70 号）都需要同一套
/// 交互骨架：整页卡片 + 步骤内容滚动区 + 底栏「返回 / 继续（完成）」+ 步骤圆点 +
/// 首步返回确认。各写一份会产生三个后果：
/// - 布局数值漂移（圆点间距、底栏高度、卡片圆角）；
/// - 同一个 bug 要修两次；
/// - 无障碍语义（「第 N 步，共 M 步」）不一致。
///
/// 因此这里只负责**布局与导航**，不关心步骤内容与完成语义：步骤内容由
/// [buildStep] 提供，最后一步的完成动作由 [onFinish] 注入（首次引导写
/// settings[223]，导入引导 Navigator.pop）。
///
/// ⚠️ **不要改 [OnboardingPage] 来复用它**：首次引导的完成语义（写
/// settings[223]、`App.offAll` 清栈）与普通引导不同，迁移风险大于收益。
/// 本骨架只服务新增的两条引导。
///
/// ## 步骤数量可以动态变化
///
/// 「下载目录选择引导」有 A/B 两条可见路径（漫画已在公共目录 = 5 步；
/// 还在旧 app 私有目录 = 6 步，多一步「让旧 app 自己迁移出来」）。调用方在
/// 用户选择分支后改变 [stepCount] 即可：本组件按当前 [stepCount] 重建圆点与
/// PageView 子项，并在越界时把当前步钳到最后一步。
///
/// ## 返回行为（显式定义，不依赖系统默认）
///
/// 用 [PopScope] 接管系统返回 / 桌面 Esc：
/// * 非首步 → 回上一步；
/// * 首步 → 默认弹「退出引导？」确认；调用方可用 [onBackPressed] 替换
///   （例如 70 号导入指引要回到自己的流程页）。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:picakeep/tools/translations.dart';

/// 整页分步引导的通用壳（布局 + 底栏 + 圆点 + 导航 + 首步返回确认）。
class GuidePageScaffold extends StatefulWidget {
  const GuidePageScaffold({
    super.key,
    required this.stepCount,
    required this.stepLabels,
    required this.buildStep,
    required this.onFinish,
    this.initialStep = 0,
    this.canAdvance,
    this.onBackPressed,
    this.finishLabel = '完成',
    this.errorText,
  })  : assert(stepCount > 0, '引导至少要有一步'),
        assert(
          stepLabels.length == stepCount,
          'stepLabels 必须与 stepCount 一致（圆点的无障碍标签）',
        );

  /// 当前可见的步骤总数（含首尾）。A/B 分支的引导可在运行时改变它。
  final int stepCount;

  /// 每个步骤圆点的语义标签（无障碍播报用），长度必须等于 [stepCount]。
  final List<String> stepLabels;

  /// 构建第 [step] 步的内容（0 起）。内容本身应是一个「短内容居中、长内容可
  /// 滚动」的纵向布局；外层滚动容器与宽度约束由本组件提供。
  final Widget Function(BuildContext context, int step) buildStep;

  /// 最后一步「完成」按钮的动作（可异步；期间按钮显示进度并禁用导航）。
  ///
  /// **不要求**它自己 pop —— 由调用方决定完成后的去向（例如写入设置成功后
  /// `Navigator.pop`）。抛出的异常会原样冒给 Flutter 错误处理；调用方要展示
  /// 失败提示时请在内部处理并配合 [errorText]。
  final Future<void> Function() onFinish;

  /// 初始落在第几步（0 起）；默认首步。
  final int initialStep;

  /// 控制某一步能否继续（返回 false 时「继续」禁用）。为空 = 每步都能继续。
  final bool Function(int step)? canAdvance;

  /// 首步按下返回的处理；为空时弹默认的「退出引导？」确认。
  final VoidCallback? onBackPressed;

  /// 最后一步「完成」按钮的文案。
  final String finishLabel;

  /// 底栏上方的错误提示（例如「目录不可用，请换一个位置」）。为空不显示。
  final String? errorText;

  @override
  State<GuidePageScaffold> createState() => _GuidePageScaffoldState();
}

class _GuidePageScaffoldState extends State<GuidePageScaffold> {
  late final PageController _controller;
  late int _step;

  /// 正在等待 [GuidePageScaffold.onFinish]（完成按钮显示进度、导航禁用）。
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    _step = widget.initialStep.clamp(0, widget.stepCount - 1);
    _controller = PageController(initialPage: _step);
  }

  @override
  void didUpdateWidget(covariant GuidePageScaffold oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 步骤数可能因为 A/B 分支切换而变化：把当前步钳回合法范围，并让 PageView
    // 跟上（jump 放在帧后，避免在 build 期间操作控制器）。
    if (_step >= widget.stepCount) {
      _step = widget.stepCount - 1;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _controller.hasClients) {
          _controller.jumpToPage(_step);
        }
      });
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool get _isLast => _step == widget.stepCount - 1;

  bool get _canAdvance =>
      !_submitting && (widget.canAdvance?.call(_step) ?? true);

  /// 跳步：越界 / 原地 / 提交中直接忽略。
  void _goTo(int step) {
    if (_submitting) return;
    if (step < 0 || step >= widget.stepCount || step == _step) return;
    setState(() => _step = step);
    if (_controller.hasClients) {
      unawaited(_controller.animateToPage(
        step,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      ));
    }
  }

  void _next() => _goTo(_step + 1);

  void _back() => _goTo(_step - 1);

  void _handleBackRequest() {
    if (_submitting) return;
    if (_step > 0) {
      _back();
      return;
    }
    final handler = widget.onBackPressed;
    if (handler != null) {
      handler();
      return;
    }
    unawaited(_confirmExit());
  }

  /// 首步返回的默认确认：确认后 pop 本引导页（调用方用 Navigator.push 进来）。
  Future<void> _confirmExit() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('退出引导？'.tl),
        content: Text('现在退出不会保存本次引导里填写的内容。'.tl),
        actions: [
          TextButton(
            key: const ValueKey('guide-exit-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text('取消'.tl),
          ),
          TextButton(
            key: const ValueKey('guide-exit-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text('退出'.tl),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    Navigator.of(context).pop();
  }

  Future<void> _finish() async {
    if (_submitting) return;
    setState(() => _submitting = true);
    try {
      await widget.onFinish();
    } finally {
      // 完成动作通常已经 pop 掉本页；此时 mounted 为 false，不再 setState。
      if (mounted) {
        setState(() => _submitting = false);
      }
    }
  }

  /// 每一步共用的滚动容器：内容短时居中，内容长（大字号 / 小屏）时可滚动。
  Widget _buildStepPage(BuildContext context, int step) {
    return KeyedSubtree(
      key: ValueKey<int>(step),
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 8),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: widget.buildStep(context, step),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _handleBackRequest();
      },
      child: Scaffold(
        backgroundColor: theme.colorScheme.surfaceContainerLow,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 640,
                  maxHeight: 560,
                ),
                child: Material(
                  color: theme.colorScheme.surface,
                  elevation: 1,
                  borderRadius: BorderRadius.circular(16),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      Expanded(
                        child: PageView(
                          controller: _controller,
                          // 禁手势滑动：与首次引导一致，避免误滑跳过未读内容。
                          physics: const NeverScrollableScrollPhysics(),
                          onPageChanged: (index) {
                            if (index != _step) {
                              setState(() => _step = index);
                            }
                          },
                          children: [
                            for (var i = 0; i < widget.stepCount; i++)
                              _buildStepPage(context, i),
                          ],
                        ),
                      ),
                      _buildBottomBar(context),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBottomBar(BuildContext context) {
    final theme = Theme.of(context);
    final errorText = widget.errorText;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (errorText != null && errorText.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                key: const ValueKey('guide-error'),
                children: [
                  Icon(
                    Icons.error_outline,
                    size: 20,
                    color: theme.colorScheme.error,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      errorText.tl,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          // 步骤圆点叠在「返回 … 继续」这一行的正中间：两个按钮宽度随文案 /
          // 字号变化，把圆点塞进 Row 会跟着漂移；Stack 以整行中心为锚点。
          Stack(
            alignment: Alignment.center,
            children: [
              Row(
                children: [
                  if (_step > 0)
                    TextButton(
                      key: const ValueKey('guide-back'),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                      ),
                      onPressed: _submitting ? null : _back,
                      child: Text('返回'.tl),
                    ),
                  const Spacer(),
                  if (_isLast)
                    FilledButton(
                      key: const ValueKey('guide-finish'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                      ),
                      onPressed: _submitting ? null : _finish,
                      child: _submitting
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text(widget.finishLabel.tl),
                    )
                  else
                    FilledButton(
                      key: const ValueKey('guide-next'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                      ),
                      onPressed: _canAdvance ? _next : null,
                      child: Text('继续'.tl),
                    ),
                ],
              ),
              IgnorePointer(
                child: Semantics(
                  label: '第 ${_step + 1} 步，共 ${widget.stepCount} 步'
                      '${_step < widget.stepLabels.length ? '：${widget.stepLabels[_step].tl}' : ''}',
                  child: Row(
                    key: const ValueKey('guide-step-indicator'),
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < widget.stepCount; i++)
                        AnimatedContainer(
                          key: ValueKey('guide-step-dot-$i'),
                          duration: const Duration(milliseconds: 180),
                          margin: const EdgeInsets.symmetric(horizontal: 3),
                          width: i == _step ? 18 : 6,
                          height: 6,
                          decoration: BoxDecoration(
                            color: i == _step
                                ? theme.colorScheme.primary
                                : theme.colorScheme.outlineVariant,
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
