/// 初次使用引导页（需求 A）与「首启分流」页面层入口。
///
/// ## 形态（5 步向导）
///
/// 欢迎 → 使用须知 → 外观 → 漫画列表显示方式 → 完成。
/// `NeverScrollableScrollPhysics` 禁手势滑动，只能点底部「返回 / 继续」
/// （与原项目一致，避免误滑跳过未读内容）；仍然没有「跳过」按钮——除「使用须知」
/// 的确认门外，每一步都能直接使用默认值继续。
///
/// ## 使用须知：30 秒倒计时 + 勾选门禁（用户看实际效果后新增）
///
/// 进入该步即开始 30 秒倒计时；倒计时期间「我已阅读并知晓」复选框**禁用（灰）**，
/// 结束后才能勾选；**未勾选时「继续」禁用**。这是全流程唯一的强制项，其余步骤
/// 依旧可以一路默认值继续。
///
/// 为什么倒计时是 30 秒：用户明确要求「必须等 30 秒倒计时结束才能勾」，目的是
/// 迫使自己/用户真的有时间扫过免责声明，而不是 1 秒点完；秒数写在常量
/// `_noticeCountdownSeconds`，不要散落到文案里。
///
/// 为什么长按两次跳过：30 秒真实等待无法在回归/联调里压缩（倒计时刻意用真实
/// 秒数，避免「测试里能过、真机上没锁」）。后门做法 = 长按复选框所在行两次、
/// 每次按住 ≥2 秒（从手指按下起算，不是 Flutter 默认长按识别后再算）即把
/// 倒计时置 0；**仅供测试**，界面上不做任何提示（不弹 SnackBar / 不显示
/// 「已长按一次」），普通用户不会感知。上线若要去掉，删
/// `_skipNoticeCountdownForTesting` 与传给 [ConsentAckRow] 的 pointer 回调即可。
///
/// 倒计时/勾选状态由共享的 [ConsentGateController] 维护（组件见
/// `components/consent_gate.dart`）；离开该步（返回 / 继续）即 `stop`，`dispose`
/// 时释放控制器。重新进入该步倒计时与勾选状态都从头开始（简单一致，避免
/// 「回来了却停在半途」的中间态，也避免「上一轮已勾选所以不用再等」被当成
/// 绕过门禁的路径）。
///
/// ## 外观：主题走弹窗，其余 4 项双列独立流动（受控草稿）
///
/// 按用户要求还原原项目外观页并**保留字号**：主题选择（settings[27]，13 档）/
/// 深色模式（32）/ 纯黑色模式（84）/ 卡片显示模式（44）/ 字号（207），共 5 项；
/// 「漫画列表显示方式」（25，连续 / 分页）单开一步（原项目也是独立设置项）。
///
/// **主题为什么改成弹窗**：13 档内联时单是这个面板就约 764px，比整张引导卡片
/// （560px）还高，后面的字号必须一路滚动才看得到；用户选择「方案 B」——主题只
/// 留一行入口（当前档位显示在副标题），点开才展开 13 档卡片面板，先把外观页里
/// 占比最大的一块折起来。
///
/// **其余 4 项为什么改成双列**（用户第三轮要求）：主题折起来后页面仍偏高，
/// 4 个竖排面板各占一行、要滚动才看得全。双列后页面高度少一截。布局是
/// **两列各自独立流动**（瀑布流）：左列 深色模式 → 卡片显示模式，右列
/// 纯黑色模式 → 字号，每个面板紧跟同列上一个面板。为什么不按行 2×2：同行两格
/// 高度天然不同，按行等高会把矮格撑出空白，按行不等高又会让下一行从较高那格
/// 底部开始、把空隙集中到较矮一侧（用户实机反馈「字号」被推到接近底部按钮）。
/// 三条实现约束：
/// * 只有主题保持整行入口（它要点开 13 档弹窗，不适合塞进格子）；
/// * 纯黑色模式被隐藏（深色模式 =「禁用」）时，右列只剩字号、从列顶开始，
///   不留空位；
/// * 窄屏 / 大字号用可用宽度判断后回退单列（顺序：深色 → 纯黑（若可见）→
///   卡片显示 → 字号），双列格子里的档位行去掉尾部勾（勾会占掉 28px，让
///   「跟随系统」这类 4 字文案折行）。
/// 细节见 [_buildAppearanceOptionGrid] / [_buildCompactOptionTile]。
///
/// 主题弹窗视觉照回收站页的 `LibraryViewSelectorAction`：`Dialog` 圆角 18、
/// 宽 280、标题行 12px、选项 `minHeight 52`、选中 `secondaryContainer`、左侧
/// 32×32 图标块、尾部 `check_circle_rounded`。该文件导出的尺寸常量全部直接
/// 引用（[libraryViewSelectorPanelMaxWidth] 等），不要在本页另写一套数值。
/// 主题档位需要色点预览，而 `LibraryViewSelectorEntry.icon` 只收 `IconData`，
/// `showLibraryViewSelector` 无法渲染色点，故弹窗在页内自建；选项行按
/// `LibraryViewSelectorTile` 的同一组常量复刻，唯一差异是图标块里放色点。
///
/// 不能复用 `LibraryViewSelectorAction`：它自带状态并直接写 `appdata`，与本页
/// 「受控草稿」冲突（选择必须先只进 [OnboardingDraft]，完成时一次落盘）。
///
/// ## 底部栏：步骤指示点在按钮行正中间
///
/// 5 个圆点原来单独占一行、贴在「返回」上方，用户要求挪到「返回」与「继续」
/// 之间（底部居中）。现在用 [Stack] 把圆点叠在「返回 … 继续」这一行的正中间：
/// 两个按钮的宽度会随文案 / 字号 / 首步有没有「返回」而变化，用固定 padding、
/// 或把圆点塞进 Row 的中间格都会跟着按钮宽度偏移；Stack 以整行中心为锚点，
/// 按钮再宽也不挪动指示点。圆点尺寸 / 颜色 / 动效不变，外层 `Semantics`
/// 仍报告「第 N 步，共 5 步」。
///
/// ## 受控草稿 + 完成时一次提交
///
/// 所有选择只写本地 [OnboardingDraft]，**不碰 `appdata.settings`**（设置页那套
/// 表单组件直写全局设置，所以不能直接搬过来）；完成时把「草稿 + 完成标记 223」
/// 合成**一个补丁**一次落盘。
///
/// 外观选择在落盘前**不做实时预览**：主题 / 深色 / 纯黑由 `MaterialApp` 从
/// `appdata.settings` 派生（见 `main.dart` 的 `PicaKeepApp`），草稿尚未落盘，
/// 调 `App.updater` 只会按旧值重建、看不到变化。因此这 5 项统一在「开始使用」
/// 落盘成功后由 [_OnboardingPageState._applyCommittedPreferences] 一次性生效
/// （深色模式同时同步给 Android 夜间模式，与设置页同款做法）。
///
/// ## 完成与失败（原项目坑①）
///
/// 完成动作先 `await commitOnboardingSettings(...)`，**落盘成功后才导航**
/// （`App.offAll` 进首启门目标页）；失败提示「保存失败，请重试」并留在本页。
/// 标记绝不在 `MainPage.initState` 里补写——那样中途退出/杀进程就永远写不到
/// 标记，下次重看整段引导。
///
/// ## 返回行为（显式定义，不依赖系统默认）
///
/// 本页是全应用**根路由**：系统返回 / 桌面 Esc 在根路由默认会退出应用
/// （`App.maybePopActiveRoute` 在根路由不可 pop），所以这里用 `PopScope` 显式
/// 接管：
/// * 非首步 → 回上一步；
/// * 首步 → 弹「退出应用？」确认；确认后才真正退出（移动端 `SystemNavigator`，
///   桌面走窗口关闭流程，见 [_OnboardingPageState._defaultQuitApplication]）。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/consent_gate.dart';
import 'package:picakeep/components/library_view_selector.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/onboarding_settings.dart';
import 'package:picakeep/foundation/pixiv_library_merge_gate.dart';
import 'package:picakeep/pages/auth_page.dart';
import 'package:picakeep/pages/main_page.dart';
import 'package:picakeep/pages/settings/pixiv_library_merge_page.dart';
import 'package:picakeep/tools/night_mode_channel.dart';
import 'package:picakeep/tools/translations.dart';
import 'package:picakeep/tools/window_exit.dart';
import 'package:window_manager/window_manager.dart';

// 126：下载设置（settings_page 的 part 文件）也需要引用这些页面符号；
// 该库已被 settings_page.dart import，因此在这里集中 export，避免改动其它库根。
export 'package:picakeep/pages/settings/pixiv_library_merge_page.dart';
export 'package:picakeep/pages/settings/pixiv_library_merge_report_page.dart';
export 'package:picakeep/pages/settings/pixiv_library_merge_residue_page.dart';
export 'package:picakeep/foundation/pixiv_library_merge.dart'
    show hasPendingPixivLibraryMerge;
export 'package:picakeep/foundation/pixiv_library_merge_models.dart'
    show kPixivLibraryMergeTaskKind;

/// 引导步骤总数（改这里会同时改步进边界与底部指示点）。
const int _onboardingStepCount = 5;

/// 有判断引用的步下标（集中命名，避免 `_step == 1` 这类裸数字散落在逻辑里）。
///
/// 外观 / 漫画列表两步只在 `PageView.children` 的**顺序**里出现，代码没有任何
/// 按它们的下标分支，因此不建常量（建了也只有「未被引用」告警）。
const int _welcomeStep = 0;
const int _noticeStep = 1;
const int _finishStep = _onboardingStepCount - 1;

/// 使用须知页的倒计时秒数（用户要求 30 秒）。
const int _noticeCountdownSeconds = 30;

/// 「长按跳过」单次有效长按的按住时长门槛（从 pointer down 起算）。
/// 两次即跳过，见文件头。
const Duration _noticeSkipLongPressThreshold = Duration(seconds: 2);

/// 「长按跳过」需要的有效长按次数（连续两次）。
const int _noticeSkipLongPressCount = 2;

/// 初次使用引导页。
///
/// 正常由首启门 [startupHome] 进入；「设置 → 关于」的重新进入也直接落到本页
/// （重进流程先由入口把标记置 `'0'`，完成时再写回 `'1'`，走的是同一条完成路径）。
class OnboardingPage extends StatefulWidget {
  const OnboardingPage({
    super.key,
    this.writeCompletion,
    this.onFinished,
    this.quitApplication,
  });

  /// 完成时的落盘入口，默认 [commitOnboardingSettings]。
  ///
  /// 只给测试注入假实现（覆盖成功 / 失败路径）；生产必须用默认值，否则标记
  /// 是否真的落盘就没有保证了。
  final Future<void> Function(Map<int, String> settingPatch)? writeCompletion;

  /// 落盘成功后的导航动作；默认 `App.offAll(startupHome(appLockSatisfied: true))`。
  ///
  /// 只给测试注入，便于断言「成功之后才导航」。
  final VoidCallback? onFinished;

  /// 首步返回确认后的「退出应用」动作；默认按平台退出（见 [_defaultQuitApplication]）。
  ///
  /// 只给测试注入，避免单测触发真实窗口 / 进程退出。
  final Future<void> Function()? quitApplication;

  @override
  State<OnboardingPage> createState() => _OnboardingPageState();
}

class _OnboardingPageState extends State<OnboardingPage> {
  final OnboardingDraft _draft = OnboardingDraft();
  final PageController _controller = PageController();

  int _step = _welcomeStep;
  bool _submitting = false;
  String? _errorText;

  // ── 使用须知门禁（30 秒倒计时 + 勾选） ──────────────────────────────────

  /// 倒计时 + 勾选状态控制器（共享实现见 `components/consent_gate.dart`）。
  ///
  /// 每次进入「使用须知」步由 [_syncNoticeCountdown] 调 `start()` 重置；页面
  /// 监听它刷新底部「继续」按钮，勾选行自身由 [ConsentAckRow] 内部订阅。
  late final ConsentGateController _noticeGate;

  // ── 长按两次跳过倒计时（仅供测试，见文件头） ────────────────────────────

  /// 按下后计「是否已按满阈值」的计时器。
  ///
  /// 为什么用 Timer 而不是 `DateTime.now()` 差值：widget 测试跑在 `FakeAsync`
  /// 上，假时钟能推进 Timer 但推不动 `DateTime.now()`，用真实时间差会让「长按
  /// 2 秒」在测试里永远判负（也就测不到这个后门）。
  Timer? _noticeHoldTimer;

  /// 正在跟踪的触点 id；多指按下时只跟踪第一根手指。
  int? _noticeHoldPointer;

  /// 本次长按是否已经达到 [_noticeSkipLongPressThreshold]。
  bool _noticeHoldReachedThreshold = false;

  /// 已完成的**有效**长按次数（未达阈值的、被取消的不算）。
  int _noticeSkipLongPresses = 0;

  @override
  void initState() {
    super.initState();
    _noticeGate = ConsentGateController(
      countdown: const Duration(seconds: _noticeCountdownSeconds),
    );
    _noticeGate.addListener(_handleNoticeGateChanged);
  }

  /// 控制器状态变化时刷新页面：勾选后底部「继续」按钮要跟着可用。
  void _handleNoticeGateChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _noticeGate.removeListener(_handleNoticeGateChanged);
    _noticeGate.dispose();
    _resetNoticeHold();
    _controller.dispose();
    super.dispose();
  }

  // ── 步骤与草稿 ───────────────────────────────────────────────────────────

  String? _currentToken(int settingIndex) {
    final settings = appdata.settings;
    if (settingIndex < 0 || settingIndex >= settings.length) return null;
    return settings[settingIndex];
  }

  /// 当前展示值：用户点选过就用草稿值，否则回落到已有设置值。
  ///
  /// 「不选也能继续」靠的就是这个回落：草稿里没有的槽不会进入提交补丁，
  /// 落盘时保留用户现有值（新用户即默认值）。
  String? _displayedToken(int settingIndex) {
    return _draft.selectionOf(settingIndex) ?? _currentToken(settingIndex);
  }

  /// 把一个设置槽的当前值归一到「选项能比较」的 token。
  ///
  /// settings[44] 是复合值 `'<显示模式>,<卡片大小>'`，比较选中项时只看逗号前
  /// 分量；其它槽（以及缺值 / 脏值）回落到第一项。缺值回落避免数组长度异常时
  /// 页面整页一片「都没选中」。
  String _displayedOptionValue(
    int settingIndex,
    List<_OnboardingSettingOption> options,
  ) {
    final raw = _displayedToken(settingIndex);
    final token = (raw ?? '').split(',').first.trim();
    for (final option in options) {
      if (option.value == token) return token;
    }
    return options.first.value;
  }

  /// settings[44] 的落盘值：只换显示模式，**保留当前卡片大小分量**。
  ///
  /// 该槽默认是 `'0,1.0'`（见 `base.dart`），卡片大小滑块（设置页「漫画块
  /// 大小」）读写的就是逗号后那一段。若引导直接写 `'0'`/`'1'`，用户的卡片大小
  /// 会被重置成默认——这是「一个 settings 槽承载两个语义」的历史包袱，必须在
  /// 写盘点保住另一段。
  String _comicTileDisplayModePatchValue(String mode) {
    final raw = _currentToken(kOnboardingComicTileDisplayModeSettingIndex);
    final parts = (raw ?? '').split(',');
    final size = parts.length >= 2 && parts[1].trim().isNotEmpty
        ? parts[1].trim()
        : '1.0';
    return '$mode,$size';
  }

  /// 记下用户的选择：只改草稿并刷新界面，**不落盘**。
  void _selectSetting(int settingIndex, String value) {
    if (_submitting) return;
    setState(() {
      _draft.select(settingIndex, value);
      _errorText = null;
    });
  }

  void _goTo(int step) {
    if (_submitting) return;
    if (step < 0 || step >= _onboardingStepCount || step == _step) return;
    final previous = _step;
    setState(() {
      _step = step;
      _errorText = null;
    });
    _syncNoticeCountdown(previous, step);
    if (_controller.hasClients) {
      unawaited(_controller.animateToPage(
        step,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      ));
    }
  }

  void _handlePageChanged(int index) {
    if (index == _step) return;
    final previous = _step;
    setState(() {
      _step = index;
      _errorText = null;
    });
    _syncNoticeCountdown(previous, index);
  }

  void _next() => _goTo(_step + 1);

  void _back() => _goTo(_step - 1);

  /// 只有「使用须知」步未勾选时拦住前进，其余步不受影响。
  bool get _noticeGateSatisfied =>
      _step != _noticeStep || _noticeGate.acknowledged;

  bool get _canGoNext => !_submitting && _noticeGateSatisfied;

  // ── 使用须知倒计时与勾选 ─────────────────────────────────────────────────

  /// 进入 / 离开「使用须知」步时切换倒计时（由 [_goTo] / [_handlePageChanged]
  /// 调用，两个入口都同步，避免动画中途跳步导致计时器泄漏）。
  void _syncNoticeCountdown(int previousStep, int nextStep) {
    if (nextStep == _noticeStep && previousStep != _noticeStep) {
      _startNoticeCountdown();
    } else if (previousStep == _noticeStep && nextStep != _noticeStep) {
      _stopNoticeCountdown();
    }
  }

  /// 开始（或重新开始）30 秒倒计时。
  ///
  /// 每次进入该步都重置：剩余 30 秒、未勾选、长按计数清零。用户返回上一步再
  /// 进来看到的是一模一样的初始态（见文件头「简单一致」）。
  void _startNoticeCountdown() {
    _resetNoticeHold();
    _noticeSkipLongPresses = 0;
    _noticeGate.start();
  }

  void _stopNoticeCountdown() {
    _resetNoticeHold();
    _noticeGate.stop();
  }

  /// 把倒计时直接置 0 并解锁复选框——**仅供测试**（见文件头）。
  ///
  /// 不做任何提示：SnackBar / 文字 / 进度都刻意没有，避免把测试后门变成用户
  /// 可发现的「跳过」入口（产品上仍然要求等满 30 秒）。
  void _skipNoticeCountdownForTesting() {
    _noticeSkipLongPresses = 0;
    _noticeGate.skipCountdownForTesting();
  }

  /// 按下「我已阅读并知晓」行时开始计按住时长。
  ///
  /// 为什么用 [Listener] 而不是 `GestureDetector.onLongPress*`：
  /// * 后者默认要按住 500ms 才识别成长按，`onLongPressStart` 之后才开始计
  ///   2 秒，用户实际得按 2.5 秒；本后门的语义是「按住满 2 秒」即从按下起算。
  /// * [Listener] 不参与手势竞技场，只旁听原始指针事件、不抢手势，因此不会
  ///   影响 [Checkbox] 的普通点击勾选。
  /// `behavior: HitTestBehavior.opaque` 保证 Row 的透明区域也能收到事件。
  void _onNoticePointerDown(PointerDownEvent event) {
    if (_noticeGate.countdownDone || _submitting) return;
    if (_noticeHoldPointer != null) return; // 多指时只跟踪第一根手指。
    _noticeHoldPointer = event.pointer;
    _noticeHoldTimer?.cancel();
    _noticeHoldReachedThreshold = false;
    _noticeHoldTimer = Timer(
      _noticeSkipLongPressThreshold,
      () => _noticeHoldReachedThreshold = true,
    );
  }

  void _onNoticePointerUp(PointerUpEvent event) {
    if (event.pointer != _noticeHoldPointer) return;
    final reached = _noticeHoldReachedThreshold;
    _resetNoticeHold();
    if (!reached || _noticeGate.countdownDone || _submitting) return;
    _noticeSkipLongPresses += 1;
    if (_noticeSkipLongPresses >= _noticeSkipLongPressCount) {
      _skipNoticeCountdownForTesting();
    }
  }

  void _onNoticePointerCancel(PointerCancelEvent event) {
    if (event.pointer != _noticeHoldPointer) return;
    _resetNoticeHold();
  }

  /// 清空本次按住状态（抬起 / 取消 / 离开该步 / dispose 共用）。
  void _resetNoticeHold() {
    _noticeHoldTimer?.cancel();
    _noticeHoldTimer = null;
    _noticeHoldReachedThreshold = false;
    _noticeHoldPointer = null;
  }

  void _setNoticeAcknowledged(bool value) {
    if (_submitting || !_noticeGate.countdownDone) return;
    _noticeGate.setAcknowledged(value);
    if (_errorText != null) {
      setState(() => _errorText = null);
    }
  }

  // ── 完成动作 ─────────────────────────────────────────────────────────────

  /// 完成动作：先落盘、成功后才导航（原项目坑①，见文件头）。
  Future<void> _finishOnboarding() async {
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _errorText = null;
    });
    final patch = _draft.toSettingPatch();
    try {
      final writer = widget.writeCompletion ?? commitOnboardingSettings;
      await writer(patch);
    } catch (error, stackTrace) {
      LogManager.addLog(
        LogLevel.error,
        'Onboarding',
        '初次引导完成落盘失败（未导航，等待重试）：$error\n$stackTrace',
      );
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _errorText = '保存失败，请重试';
      });
      return;
    }
    if (!mounted) return;
    _applyCommittedPreferences();
    setState(() => _submitting = false);
    final finished = widget.onFinished;
    if (finished != null) {
      finished();
      return;
    }
    // 完成时必然已解锁（首启门只会把未锁用户放进引导；锁用户先过 AuthPage），
    // 因此跳过锁分支，只回主页。
    App.offAll(() => startupHome(appLockSatisfied: true));
  }

  /// 让这次提交设置生效。
  ///
  /// * 深色模式：同步给 Android `UiModeManager`（下次冷启动的启动图跟着变，
  ///   与设置页 `buildAppearanceSettings` 的 onChanged 同款联动）；
  /// * 主题 / 纯黑 / 字号：`App.updater` 重建 `MaterialApp` 即从新落盘的 settings
  ///   重新派生主题（这些值没有本地缓存，读的就是 settings）；
  /// * 显示模式 / 列表翻页方式：纯显示类设置，额外发一个
  ///   `App.notifyDisplaySettingsChanged`（与设置页同约定），让已经在栈里的列表
  ///   页重建，避免首次落盘后仍显示旧布局。
  void _applyCommittedPreferences() {
    final darkMode = _draft.selectionOf(kOnboardingDarkModeSettingIndex);
    if (darkMode != null) {
      unawaited(NightModeChannel.instance.setMode(darkMode));
    }
    if (_draft.selectionOf(kOnboardingComicTileDisplayModeSettingIndex) !=
            null ||
        _draft.selectionOf(kOnboardingComicsListModeSettingIndex) != null) {
      App.notifyDisplaySettingsChanged();
    }
    App.updater?.call();
  }

  // ── 返回 / 退出 ──────────────────────────────────────────────────────────

  void _handleBackRequest() {
    if (_submitting) return;
    if (_step > 0) {
      _back();
      return;
    }
    unawaited(_confirmQuit());
  }

  Future<void> _confirmQuit() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: Text('退出应用？'.tl),
          content: Text('初次引导还没完成，现在退出后，下次启动会重新进入引导。'.tl),
          actions: [
            TextButton(
              key: const ValueKey('onboarding-quit-cancel'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text('取消'.tl),
            ),
            TextButton(
              key: const ValueKey('onboarding-quit-confirm'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text('退出'.tl),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;
    final quit = widget.quitApplication ?? _defaultQuitApplication;
    await quit();
  }

  /// 首步确认退出后的默认实现。
  ///
  /// * 移动端：`SystemNavigator.pop()` 直接关闭应用；
  /// * 桌面 Windows：先解除关窗拦截再走系统默认 `close()`（见
  ///   `tools/window_exit.dart` 的 `quitWindowsApplication`）。用户已在本页
  ///   确认过，`WindowFrame` 的 `_WindowsTrayCloseListener` 看到
  ///   `isPreventClose()==false` 会直接 return，不会二次弹「是否退出程序」。
  /// * 其它桌面（Linux）：保持现有 `destroy()`，本主题只覆盖 Windows。
  ///
  /// 失败只记日志、保持窗口：这里不做「假装已退出」的兜底（用户仍在引导页，
  /// 再按一次返回即可重试），也不能把失败当成引导完成去导航。
  Future<void> _defaultQuitApplication() async {
    if (App.isMobile) {
      await SystemNavigator.pop();
      return;
    }
    try {
      if (App.isWindows) {
        await quitWindowsApplication();
      } else {
        await windowManager.destroy();
      }
    } catch (error, stackTrace) {
      LogManager.addLog(
        LogLevel.warning,
        'Onboarding',
        '桌面退出应用失败（窗口保留，不当作引导完成）：$error\n$stackTrace',
      );
    }
  }

  // ── 构建 ─────────────────────────────────────────────────────────────────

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
                          physics: const NeverScrollableScrollPhysics(),
                          onPageChanged: _handlePageChanged,
                          children: [
                            _buildWelcomeStep(context),
                            _buildNoticeStep(context),
                            _buildAppearanceStep(context),
                            _buildComicsListStep(context),
                            _buildFinishStep(context),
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

  /// 每一步共用的滚动容器：内容短时居中，内容长（大字号 / 小屏）时可滚动。
  Widget _buildStepScroll({
    required List<Widget> children,
    CrossAxisAlignment crossAxisAlignment = CrossAxisAlignment.start,
  }) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 24, 24, 8),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: crossAxisAlignment,
            children: children,
          ),
        ),
      ),
    );
  }

  Widget _buildStepTitle(BuildContext context, String title) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Text(
        title.tl,
        style: theme.textTheme.headlineSmall?.copyWith(
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _buildParagraph(
    BuildContext context,
    String text, {
    bool secondary = true,
  }) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Text(
        text.tl,
        style: theme.textTheme.bodyLarge?.copyWith(
          height: 1.6,
          color: secondary ? theme.colorScheme.onSurfaceVariant : null,
        ),
      ),
    );
  }

  Widget _buildWelcomeStep(BuildContext context) {
    final theme = Theme.of(context);
    return _buildStepScroll(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        const SizedBox(height: 8),
        Semantics(
          image: true,
          label: 'PicaKeep',
          child: ClipRRect(
            borderRadius: BorderRadius.circular(24),
            child: Image.asset(
              'assets/app_icon.png',
              width: 96,
              height: 96,
              fit: BoxFit.cover,
              errorBuilder: (context, error, stackTrace) => Container(
                width: 96,
                height: 96,
                color: theme.colorScheme.primaryContainer,
                child: Icon(
                  Icons.menu_book_outlined,
                  size: 48,
                  color: theme.colorScheme.onPrimaryContainer,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 20),
        Text(
          '欢迎使用 PicaKeep'.tl,
          textAlign: TextAlign.center,
          style: theme.textTheme.headlineMedium?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 12),
        Text(
          ('这是一个漫画阅读、收藏与本地管理应用。\n'
                  '接下来用几步完成基础设置，所有选项都可以直接使用默认值；'
                  '完成后随时能在「设置 → 关于」重新查看本引导。')
              .tl,
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyLarge?.copyWith(
            height: 1.6,
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  // ── 第 2 步：使用须知 ────────────────────────────────────────────────────

  Widget _buildNoticeStep(BuildContext context) {
    // 文案取自 Kazumi 的免责声明结构（用户指定的参考），已适配 PicaKeep；
    // 第 7 条必须同时涵盖「本地数据」与「在线源账号/内容」，别只写本地。
    const notices = <String>[
      '本软件为开源软件，您可以免费获取和使用；若从第三方付费获取，建议向对方追责。',
      '本软件完全基于个人意愿使用，您需对自己的使用行为和所有信息承担全部责任。',
      '本软件仅供学习交流等非商业用途，严禁用于商业目的；如有商业行为，均与本软件无关。',
      '本软件不保证与所有系统或设备兼容；作者与贡献者不因使用本软件产生的技术或安全问题承担责任。',
      '作者与贡献者不承担因使用本软件造成的任何直接、间接、特殊或后果性损失的责任。',
      '使用者应遵守所在地法律法规，不得利用本软件从事任何违法违规行为。',
      '本软件不收费、不收集、不存储您的个人身份信息；收藏、阅读记录与设置保存在本机，可自行管理或备份迁移。使用在线源时，内容由对应源站提供，账号鉴权与登录信息由您自行在源站完成，本软件不保存您的密码。',
      '应用内展示的内容来自网络，版权归原作者及来源方所有；请勿传播或用于商业目的。',
    ];
    return _buildStepScroll(
      children: [
        _buildStepTitle(context, '使用须知'),
        _buildParagraph(
          context,
          '开始前请先阅读以下内容。这不需要逐项确认，勾选下方「我已阅读并知晓」即可继续。',
        ),
        const ConsentNoticeList(notices: notices),
        const SizedBox(height: 4),
        _buildNoticeAckRow(),
      ],
    );
  }

  /// 文末右对齐的「checkbox + 文案」（原项目同款位置）。
  ///
  /// 长按区域就是这一行（复选框 + 文案），不扩大到整页，避免误触；长按回调只
  /// 服务于 [_skipNoticeCountdownForTesting]，选中仍由 Checkbox 自己处理。
  /// [ConsentAckRow] 用 [Listener]（而非 GestureDetector 的长按）从 pointer down
  /// 起算 2 秒，且不参与手势竞技场，不抢 Checkbox 的点击。
  Widget _buildNoticeAckRow() {
    return ConsentAckRow(
      controller: _noticeGate,
      ackLabel: '我已阅读并知晓',
      rowKey: const ValueKey('onboarding-notice-ack-row'),
      labelKey: const ValueKey('onboarding-notice-ack-label'),
      countdownKey: const ValueKey('onboarding-notice-countdown'),
      checkboxKey: const ValueKey('onboarding-notice-ack'),
      interactive: !_submitting,
      onAcknowledgedChanged: _setNoticeAcknowledged,
      onPointerDown: _onNoticePointerDown,
      onPointerUp: _onNoticePointerUp,
      onPointerCancel: _onNoticePointerCancel,
    );
  }

  // ── 第 3 步：外观 ────────────────────────────────────────────────────────

  Widget _buildAppearanceStep(BuildContext context) {
    final darkMode = _displayedOptionValue(
      kOnboardingDarkModeSettingIndex,
      _darkModeOptions,
    );
    final pureBlackVisible = darkMode == '0' || darkMode == '2';
    return _buildStepScroll(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildStepTitle(context, '外观'),
        _buildParagraph(
          context,
          // 双列后页面已经短了很多，说明只留「选择先进草稿、完成时一次保存、
          // 不选就保留现有设置」三句；「之后可在设置里修改」由完成页说明，
          // 免得这段又占三行把第一行面板挤出首屏。
          '选择会先记入本次引导，点「开始使用」时一次保存；不选则保留现有设置。',
        ),
        _buildThemeEntryPanel(context),
        const SizedBox(height: _appearanceColumnGap),
        _buildAppearanceOptionGrid(context, pureBlackVisible: pureBlackVisible),
        const SizedBox(height: 8),
      ],
    );
  }

  /// 外观页除主题外的 4 项：双列**各自独立流动**（瀑布流），窄屏 / 大字号回退单列。
  ///
  /// 排序（用户指定）：左列 深色模式 → 卡片显示模式；右列 纯黑色模式 → 字号。
  /// 主题选择保持整行入口——它要点开 13 档弹窗，塞进格子反而更难点。
  ///
  /// 为什么不用「按行 2×2」：每格内容量不同（深色 3 档、纯黑 2 档……），按行
  /// 等高会把矮格撑出一大块空白；按行不等高又会让第 2 行从第 1 行较高那格底部
  /// 开始，空隙集中到较矮一侧（用户实机截图：「字号」被推到接近底部按钮，左侧
  /// 「卡片显示模式」下方空一大块）。两列各自 [Column] 独立流动，每个面板紧跟
  /// 同列上一个面板，空隙只留在两列各自的尾部。
  ///
  /// 与原项目一致：深色模式为「禁用」时纯黑开关没有任何效果，直接不显示（隐藏
  /// 不写盘：未点选就没有补丁项）。此时右列只有「字号」，仍从列顶开始，不留空位。
  ///
  /// 回退与视觉细节见 [_appearanceCanUseTwoColumns]：单列沿用带尾部勾的
  /// [LibraryViewSelectorTile]；双列用去掉尾部勾的紧凑行
  /// （[_buildCompactOptionTile]）。
  Widget _buildAppearanceOptionGrid(
    BuildContext context, {
    required bool pureBlackVisible,
  }) {
    return LayoutBuilder(
      builder: (context, constraints) {
        if (!_appearanceCanUseTwoColumns(context, constraints.maxWidth)) {
          return Column(
            key: const ValueKey('onboarding-appearance-single-column'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _buildOptionPanel(
                context,
                title: '深色模式',
                settingIndex: kOnboardingDarkModeSettingIndex,
                options: _darkModeOptions,
              ),
              if (pureBlackVisible) ...[
                const SizedBox(height: _appearanceColumnGap),
                _buildOptionPanel(
                  context,
                  title: '纯黑色模式',
                  settingIndex: kOnboardingPureBlackSettingIndex,
                  options: _pureBlackOptions,
                ),
              ],
              const SizedBox(height: _appearanceColumnGap),
              _buildOptionPanel(
                context,
                title: '卡片显示模式',
                settingIndex: kOnboardingComicTileDisplayModeSettingIndex,
                options: _comicTileDisplayModeOptions,
                patchValueBuilder: _comicTileDisplayModePatchValue,
              ),
              const SizedBox(height: _appearanceColumnGap),
              _buildOptionPanel(
                context,
                title: '字号',
                settingIndex: kOnboardingAppTextScaleSettingIndex,
                options: _appTextScaleOptions,
              ),
            ],
          );
        }

        final Widget darkModePanel = _buildCompactOptionPanel(
          context,
          key: _appearancePanelKey(kOnboardingDarkModeSettingIndex),
          title: '深色模式',
          settingIndex: kOnboardingDarkModeSettingIndex,
          options: _darkModeOptions,
        );
        final Widget pureBlackPanel = _buildCompactOptionPanel(
          context,
          key: _appearancePanelKey(kOnboardingPureBlackSettingIndex),
          title: '纯黑色模式',
          settingIndex: kOnboardingPureBlackSettingIndex,
          options: _pureBlackOptions,
        );
        final Widget displayModePanel = _buildCompactOptionPanel(
          context,
          key: _appearancePanelKey(
            kOnboardingComicTileDisplayModeSettingIndex,
          ),
          title: '卡片显示模式',
          settingIndex: kOnboardingComicTileDisplayModeSettingIndex,
          options: _comicTileDisplayModeOptions,
          patchValueBuilder: _comicTileDisplayModePatchValue,
        );
        final Widget textScalePanel = _buildCompactOptionPanel(
          context,
          key: _appearancePanelKey(kOnboardingAppTextScaleSettingIndex),
          title: '字号',
          settingIndex: kOnboardingAppTextScaleSettingIndex,
          options: _appTextScaleOptions,
        );

        // 两列各自独立流动（瀑布流），而不是按行 2×2：同一行两格高度天然不同，
        // 按行等高会把矮格撑出空白，按行不等高又会让下一行从较高那格底部开始、
        // 把空隙全部集中到较矮一侧。两列各自排自己的面板，每个面板紧跟同列上
        // 一个，空隙只留在两列尾部；纯黑隐藏时右列只剩字号，仍从列顶开始。
        return Row(
          key: const ValueKey('onboarding-appearance-grid'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(
              child: Column(
                key: const ValueKey('onboarding-appearance-column-left'),
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  darkModePanel,
                  const SizedBox(height: _appearanceColumnGap),
                  displayModePanel,
                ],
              ),
            ),
            const SizedBox(width: _appearanceColumnGap),
            Expanded(
              child: Column(
                key: const ValueKey('onboarding-appearance-column-right'),
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  if (pureBlackVisible) ...[
                    pureBlackPanel,
                    const SizedBox(height: _appearanceColumnGap),
                  ],
                  textScalePanel,
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  /// 双列是否放得下（按可用宽度与字号实测判断，不写死屏幕宽度）。
  ///
  /// 每格宽 = (可用宽度 - 列间距) / 2；紧凑选项行的固定开销是
  /// [_appearanceCompactTileFixedWidth]（行内边距 8×2、容器内边距 8×2、
  /// 图标块 32、图标与文字间距 8），剩下的才是档位文字宽度。最长档位文案
  /// 「跟随系统」有 [_appearanceCompactLabelMaxCharacters] 个汉字，按实际放大后
  /// 的字号计算需要多宽，再留 4px 余量。
  ///
  /// 两道门槛任一不满足就回退单列：
  /// * 可用宽度 < [_appearanceTwoColumnMinWidth]：320dp 屏扣掉卡片与页面内边距
  ///   只剩 240px，双列会把档位名挤成竖排/截断，宁可竖排面板；
  /// * 实际字号下 4 个字放不进一格：大字号时双列同样会截断，回退单列才能完整
  ///   显示（同时也保证双列里文字永远单行，见 [_buildCompactOptionTile]）。
  bool _appearanceCanUseTwoColumns(
    BuildContext context,
    double availableWidth,
  ) {
    if (availableWidth < _appearanceTwoColumnMinWidth) return false;
    final columnWidth = (availableWidth - _appearanceColumnGap) / 2;
    final labelWidth = columnWidth - _appearanceCompactTileFixedWidth;
    final scaledFontSize =
        MediaQuery.textScalerOf(context).scale(_appearanceCompactLabelFontSize);
    return labelWidth >=
        scaledFontSize * _appearanceCompactLabelMaxCharacters + 4;
  }

  /// 双列格子里的一项设置：面板外壳 + 无尾部勾的紧凑选项行。
  Widget _buildCompactOptionPanel(
    BuildContext context, {
    Key? key,
    required String title,
    required int settingIndex,
    required List<_OnboardingSettingOption> options,
    String Function(String value)? patchValueBuilder,
  }) {
    final selected = _displayedOptionValue(settingIndex, options);
    return _buildSettingPanel(
      context,
      key: key,
      title: title,
      children: <Widget>[
        for (final option in options)
          _buildCompactOptionTile(
            context,
            settingIndex: settingIndex,
            option: option,
            selected: option.value == selected,
            onTap: option.value == selected
                ? () {}
                : () => _selectSetting(
                      settingIndex,
                      patchValueBuilder?.call(option.value) ?? option.value,
                    ),
          ),
      ],
    );
  }

  /// 双列格子里的一个档位行：视觉照 [LibraryViewSelectorTile]，但**去掉尾部
  /// `check_circle_rounded`**、水平留白更紧（h8 内边距 / 8px 图标间距）。
  ///
  /// 为什么去掉尾部勾：一格只有一百多 px，行内固定开销 72px（左右内边距、图标
  /// 块、图标与文字间距），尾部勾再加 28px 后「跟随系统」这类 4 字档位名必然
  /// 折行、把双列撑成竖长条（用户已确认可以去掉勾）。选中态仍由两处表达：
  /// `secondaryContainer` 铺底 + 左侧图标块底色变浅、标题加粗，辨识度不受影响。
  ///
  /// 档位文字强制单行 + 省略号：两列各自流动时，每个面板的高度直接决定同列
  /// 下一个面板的起点，固定单行可避免文案折行带来额外高低差；回退判断已经保证
  /// 放得下，正常不会真的出现省略号。尾部不再留 20px 的勾位，文字因此能多排
  /// 1 个字。
  Widget _buildCompactOptionTile(
    BuildContext context, {
    required int settingIndex,
    required _OnboardingSettingOption option,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final colors = Theme.of(context).colorScheme;
    final titleColor =
        selected ? colors.onSecondaryContainer : colors.onSurface;
    final iconColor =
        selected ? colors.onSecondaryContainer : colors.onSurfaceVariant;
    return Padding(
      key: ValueKey('onboarding-option-$settingIndex-${option.value}'),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: InkWell(
        borderRadius: BorderRadius.circular(libraryViewSelectorTileRadius),
        onTap: _submitting ? null : onTap,
        child: Container(
          constraints: const BoxConstraints(
            minHeight: libraryViewSelectorTileMinHeight,
          ),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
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
                  borderRadius:
                      BorderRadius.circular(_themePickerIconBoxRadius),
                ),
                child: Icon(
                  option.icon ?? Icons.tune,
                  size: libraryViewSelectorIconSize,
                  color: iconColor,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  option.label.tl,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    color: titleColor,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 卡片式面板外壳（视觉参考 `components/library_view_selector.dart` 的面板：
  /// 圆角 18、标题 12px `onSurfaceVariant`、选项行内边距 h8/v2）。
  ///
  /// 这里自建外壳而不是复用 `showLibraryViewSelector`：那个是「按钮 → Dialog」
  /// 形态，而本页除主题入口外的选项要求**直接摊在页面上**（用户明确不要所有项
  /// 都点按钮才展开）。[title] 传 null 时不渲染标题行——主题入口行自带标题，
  /// 再套一个分组标题会重复「主题选择」。
  ///
  /// [key] 只给双列格子用（测试要按 key 量格子位置与宽度），单列模式不需要。
  Widget _buildSettingPanel(
    BuildContext context, {
    Key? key,
    String? title,
    required List<Widget> children,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(vertical: 4),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: colors.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
              child: Text(
                title.tl,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
          ...children,
          const SizedBox(height: 4),
        ],
      ),
    );
  }

  /// 一个设置项：面板 + 每条选项一行（[LibraryViewSelectorTile] 无状态视觉）。
  ///
  /// 选中态与点击都走 [OnboardingDraft]，**不碰 appdata**；`enabled` 只用于
  /// 提交中的短暂禁用，保证落盘那一下不会又改草稿。
  Widget _buildOptionPanel(
    BuildContext context, {
    required String title,
    required int settingIndex,
    required List<_OnboardingSettingOption> options,
    String Function(String value)? patchValueBuilder,
  }) {
    final selected = _displayedOptionValue(settingIndex, options);
    return _buildSettingPanel(
      context,
      title: title,
      children: [
        for (final option in options)
          LibraryViewSelectorTile<String>(
            key: ValueKey('onboarding-option-$settingIndex-${option.value}'),
            entry: LibraryViewSelectorEntry<String>(
              value: option.value,
              label: option.label,
              icon: option.icon ?? Icons.tune,
              enabled: !_submitting,
            ),
            selected: option.value == selected,
            onTap: option.value == selected
                ? () {}
                : () => _selectSetting(
                      settingIndex,
                      patchValueBuilder?.call(option.value) ?? option.value,
                    ),
          ),
      ],
    );
  }

  /// 主题选择入口：一行「图标 + 标题 + 当前档位 + 箭头」，点击弹窗。
  ///
  /// 13 档内联时仅选项行就 728px（见文件头），所以这里只留入口。入口沿用
  /// [_buildSettingPanel] 的卡片外壳（圆角 18 / `surfaceContainerLow` /
  /// `outlineVariant` 描边），与其余 4 个内联面板同一视觉；行高与图标块尺寸
  /// 也引用 `library_view_selector.dart` 的导出常量，避免两套卡片样式分叉。
  Widget _buildThemeEntryPanel(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final selected = _displayedOptionValue(
      kOnboardingThemeSettingIndex,
      _themeOptions,
    );
    final selectedLabel =
        _themeOptions.firstWhere((option) => option.value == selected).label;
    return _buildSettingPanel(
      context,
      key: const ValueKey('onboarding-theme-panel'),
      children: <Widget>[
        Padding(
          key: const ValueKey('onboarding-theme-entry'),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          child: InkWell(
            borderRadius: BorderRadius.circular(libraryViewSelectorTileRadius),
            onTap: _submitting ? null : () => _showThemePicker(context),
            child: Container(
              constraints: const BoxConstraints(
                minHeight: libraryViewSelectorTileMinHeight,
              ),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: <Widget>[
                  Container(
                    width: libraryViewSelectorIconBoxSize,
                    height: libraryViewSelectorIconBoxSize,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: colors.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(
                        _themePickerIconBoxRadius,
                      ),
                    ),
                    child: Icon(
                      Icons.color_lens,
                      size: libraryViewSelectorIconSize,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: <Widget>[
                        Text(
                          '主题选择'.tl,
                          style: TextStyle(
                            fontSize: 14,
                            color: colors.onSurface,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          selectedLabel.tl,
                          key: const ValueKey('onboarding-theme-value'),
                          style: TextStyle(
                            fontSize: 11,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Icon(
                    Icons.chevron_right,
                    size: 20,
                    color: colors.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 打开主题弹窗；用户选中后把值写进草稿。
  ///
  /// 视觉照 `library_view_selector.dart` 的 `showLibraryViewSelector`（回收站
  /// 页用的同一套面板）：右上对齐、顶部 72 / 右侧 12 / 左侧 80 的贴边内边距、
  /// 宽 280、圆角 18、高度上限 0.6 屏——尺寸全部引用该文件导出的常量。之所以
  /// 不直接调用那个函数：它的选项行只支持 `IconData`，主题色点渲染不了。
  Future<void> _showThemePicker(BuildContext context) async {
    if (_submitting) return;
    final selected = _displayedOptionValue(
      kOnboardingThemeSettingIndex,
      _themeOptions,
    );
    final picked = await showDialog<String>(
      context: context,
      // 与 `showLibraryViewSelector` 一致：透明遮罩，面板像从入口旁展开。
      barrierColor: Colors.transparent,
      builder: (dialogContext) {
        return Dialog(
          insetPadding: libraryViewSelectorPanelInset,
          alignment: Alignment.topRight,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(_themePickerPanelRadius),
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: libraryViewSelectorPanelMaxWidth,
              maxHeight: MediaQuery.sizeOf(dialogContext).height *
                  libraryViewSelectorPanelMaxHeightFactor,
            ),
            child: _buildThemePickerContent(dialogContext, selected),
          ),
        );
      },
    );
    if (!mounted || picked == null) return;
    _selectSetting(kOnboardingThemeSettingIndex, picked);
  }

  /// 主题弹窗内容：标题行 + 13 档选项（视觉与 `showLibraryViewSelector` 同款）。
  Widget _buildThemePickerContent(BuildContext context, String selected) {
    final colors = Theme.of(context).colorScheme;
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Text(
              '主题选择'.tl,
              style: TextStyle(
                color: colors.onSurfaceVariant,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          for (final option in _themeOptions)
            _buildThemeOptionTile(
              context,
              option,
              selected: option.value == selected,
              onTap: () => Navigator.of(context).pop(option.value),
            ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  /// 弹窗里的一个主题档位行。
  ///
  /// 视觉与 [LibraryViewSelectorTile] 完全一致（尺寸/圆角全部引用该文件的导出
  /// 常量），唯一差异是左侧 32×32 图标块里放主题色点而不是图标。
  Widget _buildThemeOptionTile(
    BuildContext context,
    _OnboardingSettingOption option, {
    required bool selected,
    required VoidCallback onTap,
  }) {
    final colors = Theme.of(context).colorScheme;
    final titleColor =
        selected ? colors.onSecondaryContainer : colors.onSurface;
    return Padding(
      key: ValueKey(
        'onboarding-option-$kOnboardingThemeSettingIndex-${option.value}',
      ),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: InkWell(
        borderRadius: BorderRadius.circular(libraryViewSelectorTileRadius),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(
            minHeight: libraryViewSelectorTileMinHeight,
          ),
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
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: selected
                      ? colors.surface.withValues(alpha: 0.65)
                      : colors.surfaceContainerHighest,
                  borderRadius:
                      BorderRadius.circular(_themePickerIconBoxRadius),
                ),
                child: Container(
                  width: _themeSwatchSize,
                  height: _themeSwatchSize,
                  decoration: BoxDecoration(
                    color: _themeSwatchColor(context, option.value),
                    shape: BoxShape.circle,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  option.label.tl,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    color: titleColor,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 20,
                child: selected
                    ? Icon(
                        Icons.check_circle_rounded,
                        size: 20,
                        color: colors.primary,
                      )
                    : null,
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ── 第 4 步：漫画列表显示方式 ────────────────────────────────────────────

  Widget _buildComicsListStep(BuildContext context) {
    final theme = Theme.of(context);
    return _buildStepScroll(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildStepTitle(context, '漫画列表显示方式'),
        _buildParagraph(
          context,
          '连续：滑到底部自动加载下一页；分页：手动翻页。'
          '不选会保留当前设置（首次安装默认「连续」），之后可在「设置 → 浏览」中修改。',
        ),
        _buildOptionPanel(
          context,
          title: '翻页方式',
          settingIndex: kOnboardingComicsListModeSettingIndex,
          options: _comicsListModeOptions,
        ),
        const SizedBox(height: 12),
        Text(
          '提示：这项只影响列表如何翻页，不影响阅读器里的连续 / 分页。'.tl,
          style: theme.textTheme.bodySmall?.copyWith(
            height: 1.4,
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  // ── 第 5 步：完成 ────────────────────────────────────────────────────────

  Widget _buildFinishStep(BuildContext context) {
    final theme = Theme.of(context);
    return _buildStepScroll(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        const SizedBox(height: 16),
        Icon(
          Icons.task_alt,
          size: 64,
          color: theme.colorScheme.primary,
        ),
        const SizedBox(height: 16),
        Text(
          '准备就绪'.tl,
          style: theme.textTheme.headlineMedium?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 12),
        Text(
          ('点击「开始使用」保存本次引导。\n'
                  '之后可以在「设置 → 关于」重新查看或调整这些内容。')
              .tl,
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyLarge?.copyWith(
            height: 1.6,
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  // ── 底部操作栏 ───────────────────────────────────────────────────────────

  Widget _buildBottomBar(BuildContext context) {
    final theme = Theme.of(context);
    final isLast = _step == _finishStep;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_errorText != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                key: const ValueKey('onboarding-save-error'),
                children: [
                  Icon(
                    Icons.error_outline,
                    size: 20,
                    color: theme.colorScheme.error,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _errorText!.tl,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          // 步骤指示点叠在「返回 … 继续」这一行的正中间（用户要求：底部居中、
          // 返回与继续之间）。用 [Stack] 以整行中心为锚点，而不是把圆点塞进 Row
          // 的中间格：两个按钮的宽度随文案 / 字号 / 首步有没有「返回」变化，
          // 塞进 Row 会让圆点跟着按钮宽度偏移。IgnorePointer 保证圆点不会挡住
          // 按钮点击（圆点自身没有手势）。
          Stack(
            alignment: Alignment.center,
            children: [
              Row(
                children: [
                  if (_step > 0)
                    TextButton(
                      key: const ValueKey('onboarding-back'),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                      ),
                      onPressed: _submitting ? null : _back,
                      child: Text('返回'.tl),
                    ),
                  const Spacer(),
                  if (isLast)
                    FilledButton(
                      key: const ValueKey('onboarding-finish'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                      ),
                      onPressed: _submitting ? null : _finishOnboarding,
                      child: _submitting
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text('开始使用'.tl),
                    )
                  else
                    FilledButton(
                      key: const ValueKey('onboarding-next'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                      ),
                      // 「使用须知」未勾选时禁用（唯一的门禁），其余步照常可继续。
                      onPressed: _canGoNext ? _next : null,
                      child: Text('继续'.tl),
                    ),
                ],
              ),
              IgnorePointer(
                child: Semantics(
                  label: '第 ${_step + 1} 步，共 $_onboardingStepCount 步',
                  child: Row(
                    key: const ValueKey('onboarding-step-indicator'),
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < _onboardingStepCount; i++)
                        AnimatedContainer(
                          key: ValueKey('onboarding-step-dot-$i'),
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

/// 应用首帧分流（**锁在前**）：应用锁 → 未完成引导 → 主页。
///
/// ## 为什么必须只有一个入口
///
/// `main.dart` 的 `home:` 与 `AuthPage` 首次解锁后的落点都必须经过这里。
/// 只改 `home:` 的话，开了应用锁的用户解锁后会被直接送进主页、永远看不到
/// 引导（调研 §4.4-⑤）；两处各写一份判据又会在以后改槽位时分叉。
///
/// ## 为什么 [appLockSatisfied] 只由 `AuthPage` 首解后传 true
///
/// 应用锁开关的语义是「**回到前台**需重新验证」，解锁后 `settings[13]` 仍是
/// `'1'`；首解落点若再按锁判一次会又回 `AuthPage`（死循环）。但首解后仍必须
/// 补判引导，否则开了应用锁的用户永远看不到引导。
///
/// 三个目标页都是 `const` 构造，切换不会重建整棵应用树。
Widget startupHome({bool appLockSatisfied = false}) {
  switch (resolveStartupHome(
    appdata.settings,
    appLockSatisfied: appLockSatisfied,
  )) {
    case StartupDestination.auth:
      return const AuthPage();
    case StartupDestination.onboarding:
      return const OnboardingPage();
    case StartupDestination.main:
      return _startupMainHome();
  }
}

/// 锁与引导都通过后的主页入口。
///
/// 只有启动闸门快照里确有未完成（可解析或损坏）的合并 journal 时才包一层
/// 恢复 Host；没有 journal 时保持原样的 `MainPage`（既有启动门测试的契约）。
/// Host 只读状态、不自动 resume，且不会出现在 Auth/Onboarding 之前。
Widget _startupMainHome() {
  final gate = PixivLibraryMergeGate.instance;
  if (gate.startupPending || gate.startupCorrupt) {
    return const PixivLibraryMergeRecoveryHost(child: MainPage());
  }
  return const MainPage();
}

/// 引导里的一个可选档位（值 = 写进 settings 的 token，label = 显示文案）。
///
/// 值沿用设置页现有枚举 token，不发明新格式；label 在渲染时套 `.tl`。
class _OnboardingSettingOption {
  const _OnboardingSettingOption({
    required this.value,
    required this.label,
    this.icon,
  });

  /// 写入 settings 的原始 token（与设置页一致）。
  final String value;

  /// 显示给用户的文案（`.tl` 在渲染时套用）。
  final String label;

  /// 选项行左侧图标块里的图标；主题档位用色点渲染，不传（见
  /// `_buildThemeOptionTile`）。
  final IconData? icon;
}

/// 主题档位（settings[27]）：`dynamic` + 12 个色名，顺序与 `main.dart`
/// 的 `_seedColors` 严格一致（数组下标即写入 settings 的值），不要重排。
///
/// 主题选项不配 `icon`：左侧图标块里放的是色点（见 `_buildThemeOptionTile`），
/// 配了图标也用不上，只会误导后来人以为图标参与渲染。
const List<_OnboardingSettingOption> _themeOptions = <_OnboardingSettingOption>[
  _OnboardingSettingOption(value: '0', label: 'dynamic'),
  _OnboardingSettingOption(value: '1', label: 'red'),
  _OnboardingSettingOption(value: '2', label: 'pink'),
  _OnboardingSettingOption(value: '3', label: 'purple'),
  _OnboardingSettingOption(value: '4', label: 'indigo'),
  _OnboardingSettingOption(value: '5', label: 'blue'),
  _OnboardingSettingOption(value: '6', label: 'cyan'),
  _OnboardingSettingOption(value: '7', label: 'teal'),
  _OnboardingSettingOption(value: '8', label: 'green'),
  _OnboardingSettingOption(value: '9', label: 'lime'),
  _OnboardingSettingOption(value: '10', label: 'yellow'),
  _OnboardingSettingOption(value: '11', label: 'amber'),
  _OnboardingSettingOption(value: '12', label: 'orange'),
];

/// 主题档位 → 预览色点颜色（`'0'` dynamic 跟随主题色，单独处理）。
///
/// 与设置页 `_themeColorForValue` / `main.dart` 的 `_seedColors` 同源（同一批
/// Material 色），这里不 import 设置页：那是 `part of settings_page.dart` 的
/// 私有实现，引导页也不该依赖设置页的内部函数。
const Map<String, Color> _themeSwatchColors = <String, Color>{
  '1': Colors.red,
  '2': Colors.pink,
  '3': Colors.purple,
  '4': Colors.indigo,
  '5': Colors.blue,
  '6': Colors.cyan,
  '7': Colors.teal,
  '8': Colors.green,
  '9': Colors.lime,
  '10': Colors.yellow,
  '11': Colors.amber,
  '12': Colors.orange,
};

/// 主题弹窗面板圆角。
///
/// `library_view_selector.dart` 的 `showLibraryViewSelector` 里 18 是字面量、
/// 没有导出成常量；这里集中一处，改那边时同步（面板其余尺寸都引用其导出常量）。
const double _themePickerPanelRadius = 18;

/// 选项行左侧图标块的圆角（主题弹窗与外观页双列紧凑行共用）。
///
/// 与 `LibraryViewSelectorTile` 的 `BorderRadius.circular(10)` 一致；该文件同样
/// 没有导出这个值，集中一处方便随上游同步。
const double _themePickerIconBoxRadius = 10;

/// 主题选项图标块内色点的直径（32 的块里留白 8）。
///
/// 旧的内联主题面板用的就是 16；`library_view_selector.dart` 的图标块只接受
/// `IconData`，没有可引用的色点尺寸。
const double _themeSwatchSize = 16;

/// 双列布局的列间距（同列上下两个面板之间也用同一个值）。
const double _appearanceColumnGap = 12;

/// 外观页双列所需的最小「可用宽度」（内容区宽度，已扣掉卡片与页面左右内边距）。
///
/// 每格宽 = (可用宽度 - 间距) / 2；双列紧凑选项行的固定开销是
/// [_appearanceCompactTileFixedWidth]，最长档位文案「跟随系统」有
/// [_appearanceCompactLabelMaxCharacters] 个 14px 汉字，再留 4px 余量，所以列宽
/// 至少 132px、可用宽度至少 276px：360dp 屏扣掉内外边距剩 280px 刚好排得下，
/// 320dp 屏只剩 240px —— 双列会把档位名挤成竖排或截断，直接回退单列（宁可
/// 面板竖排，也不要截断档位名）。可用宽度还随字号一起判断，见页面里的
/// `_appearanceCanUseTwoColumns`。
const double _appearanceTwoColumnMinWidth = 276;

/// 双列紧凑选项行的固定水平开销：行内边距 8×2 + 容器内边距 8×2 + 图标块 32
/// + 图标与文字间距 8。剩下的才是档位文字可用的宽度。
///
/// 比 [LibraryViewSelectorTile] 的 h12 内边距 / 12 间距更紧：双列每格只有
/// 一百多 px，360dp 屏（国内常见）单靠省下的这 12px 才能让「跟随系统」单行
/// 放下。圆角、行高、图标块尺寸仍与共享组件一致，视觉差异只在水平留白。
const double _appearanceCompactTileFixedWidth = 72;

/// 双列紧凑选项行的档位文字字号（与 [LibraryViewSelectorTile] 一致）。
const double _appearanceCompactLabelFontSize = 14;

/// 档位文案里最长的汉字数（「跟随系统」），用于判断双列是否放得下。
const int _appearanceCompactLabelMaxCharacters = 4;

/// 双列面板的测试 key（按 settings 下标区分，测试用来断言列归属与位置）。
Key _appearancePanelKey(int settingIndex) =>
    ValueKey<String>('onboarding-appearance-panel-$settingIndex');

Color _themeSwatchColor(BuildContext context, String value) {
  if (value == '0') return Theme.of(context).colorScheme.primary;
  return _themeSwatchColors[value] ?? Theme.of(context).colorScheme.outline;
}

/// 深色模式（settings[32]）：`'0'` 跟随系统 / `'1'` 禁用 / `'2'` 启用。
const List<_OnboardingSettingOption> _darkModeOptions =
    <_OnboardingSettingOption>[
  _OnboardingSettingOption(
    value: '0',
    label: '跟随系统',
    icon: Icons.brightness_auto,
  ),
  _OnboardingSettingOption(
    value: '1',
    label: '禁用',
    icon: Icons.light_mode_outlined,
  ),
  _OnboardingSettingOption(
    value: '2',
    label: '启用',
    icon: Icons.dark_mode,
  ),
];

/// 纯黑色模式（settings[84]）：用两档选项行而不是原项目的 Switch。
///
/// 用户第二轮要求「5 项全部走卡片式选项行」，开关与选项行混排会让同一页出现
/// 两种控件语言；两档（关闭 / 开启）语义与 Switch 完全等价，落盘仍是 `'0'`/`'1'`。
const List<_OnboardingSettingOption> _pureBlackOptions =
    <_OnboardingSettingOption>[
  _OnboardingSettingOption(
    value: '0',
    label: '关闭',
    icon: Icons.remove_red_eye_outlined,
  ),
  _OnboardingSettingOption(
    value: '1',
    label: '开启',
    icon: Icons.remove_red_eye,
  ),
];

/// 卡片显示模式（settings[44] 的模式分量）：`'0'` 详细 / `'1'` 简略。
///
/// 图标按用户反馈「对调」：详细 = 一行一条、信息多 → 列表图标；简略 = 卡片小、
/// 信息少 → 网格图标。此前是反过来的（详细配网格），不形象。
const List<_OnboardingSettingOption> _comicTileDisplayModeOptions =
    <_OnboardingSettingOption>[
  _OnboardingSettingOption(
    value: '0',
    label: '详细',
    icon: Icons.view_list,
  ),
  _OnboardingSettingOption(
    value: '1',
    label: '简略',
    icon: Icons.view_module,
  ),
];

/// 字号（settings[207]）：`'0'`..`'4'`，与原项目 / 设置页同档位。
const List<_OnboardingSettingOption> _appTextScaleOptions =
    <_OnboardingSettingOption>[
  _OnboardingSettingOption(
    value: '0',
    label: '跟随系统',
    icon: Icons.sync,
  ),
  _OnboardingSettingOption(
    value: '1',
    label: '小',
    icon: Icons.text_fields,
  ),
  _OnboardingSettingOption(
    value: '2',
    label: '标准',
    icon: Icons.format_size,
  ),
  _OnboardingSettingOption(
    value: '3',
    label: '大',
    icon: Icons.title,
  ),
  _OnboardingSettingOption(
    value: '4',
    label: '特大',
    icon: Icons.notes,
  ),
];

/// 漫画列表显示方式（settings[25]）：`'0'` 连续 / `'1'` 分页。
const List<_OnboardingSettingOption> _comicsListModeOptions =
    <_OnboardingSettingOption>[
  _OnboardingSettingOption(
    value: '0',
    label: '连续',
    icon: Icons.view_list,
  ),
  _OnboardingSettingOption(
    value: '1',
    label: '分页',
    icon: Icons.menu_book_outlined,
  ),
];
