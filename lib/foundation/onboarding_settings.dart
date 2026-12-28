/// 初次使用引导的完成标记、首启分流判据与「受控草稿」模型。
///
/// ## 为什么单独一个文件
///
/// * 完成标记落在 `settings[223]`（18 计划新布局「其他/系统」段预留位，见
///   [kSettingsGuideCompletionSlot]）。判据集中在这里，`main.dart` 的首帧门、
///   `AuthPage` 首解后的落点、「关于页重新进入引导」入口都引用同一份判据，
///   才不会再出现「主页进得去、开了应用锁的用户却看不到引导」这种分叉；
/// * 判据是纯函数（直接接受 `List<String>`），单元测试可以自己构造数组断言，
///   不需要拉起整条 appdata 启动链。
///
/// 本文件**不 import 页面**：首启分流结果用 [StartupDestination] 表达，
/// 「结果 → 具体页面」的映射放在页面层
/// （`pages/onboarding/onboarding_page.dart` 的 `startupHome`）。
library;

import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/appearance_settings.dart';
import 'package:picakeep/foundation/comics_list_mode.dart';

import 'settings_layout_map.dart';

/// 引导完成标记在 settings 数组中的下标。
///
/// 落点 = [kSettingsGuideCompletionSlot]（223，其他/系统段 222..225 的预留位）。
/// 为什么不用独立 prefs 键：用户已拍板标记随 settings 走（与全项目设置读写、
/// 备份迁移体系一致）；223 已在 18 计划登记为「引导完成标记」专用，不得被
/// 其它功能占用，也不随备份导入覆盖（导入只写前缀 0..94 + 高号白名单）。
const int kOnboardingCompletedSettingIndex = kSettingsGuideCompletionSlot;

/// 「引导已完成」的存储值：只认精确的 `'1'`。
const String kOnboardingCompletedValue = '1';

/// 「引导是否已完成」的唯一判据。
///
/// 只有 `'1'` 算完成：`'0'`、空串、数组短于 224 项、`'true'`/`' 1 '` 等脏值
/// 一律按未完成处理。为什么不做「非 `'0'` 即完成」的宽松判据：老盘/旧备份补齐
/// 时补进来的值不保证恰为 `'0'`（`base.dart` 的 `_ensureCurrentSettingsLength`
/// 注释已说明可能是空串），宽松判据会把从没走过引导的用户直接放进主页。
bool isOnboardingCompleted(List<String> settings) {
  if (settings.length <= kOnboardingCompletedSettingIndex) return false;
  return settings[kOnboardingCompletedSettingIndex] ==
      kOnboardingCompletedValue;
}

/// 应用锁（「回到前台强制重新登录」开关）在 settings 中的下标。
///
/// 语义定义在 `foundation/user_data_transfer.dart` 的
/// `requireAuthOnResumeSettingIndex`（=13，冻结前缀区）。这里不 import 那个
/// 文件：它连带 `dart:ffi` / sqlite / isolate 的整个导入栈，而启动分流只需要
/// 一个下标。索引属于**冻结前缀区**的契约（18 计划规定 0..94 永不改号），
/// 两处不一致会被 `test/onboarding_settings_test.dart` 的同值断言拦下。
const int kStartupAppLockSettingIndex = 13;

/// 引导页可写入的设置槽位（值全部沿用设置页既有枚举 token，不发明新格式）。
///
/// 本轮按用户反馈调整了引导内容：外观步**还原原项目外观页的选项**（主题选择 /
/// 深色模式 / 纯黑色模式 / 显示模式 / 字号，共 5 项），「漫画列表显示方式」
/// 单开一步。用户第一轮曾要求把字号移出外观页（嫌整页太高、下方内容被挡），
/// 第二轮又改为**保留并放最后一项**——高度问题的根因是把列表方式与外观挤在
/// 同一页，拆页后单页再长也只是滚动；字号仍是用户高频项，原项目外观页也有。
///
/// 为什么集中命名：页面代码不出现裸下标；槽位与设置页同源，将来设置页若出现
/// 同名常量应改为引用并删除本层常量（`test/onboarding_settings_test.dart` 有
/// 同值断言防漂移）。
///
/// 深色模式（`settings[32]`）：`'0'` 跟随系统 / `'1'` 禁用 / `'2'` 启用。
/// 该槽目前没有命名常量（`main.dart` 的主题解析与设置页都用字面量 32）。
const int kOnboardingDarkModeSettingIndex = 32;

/// 主题选择（`settings[27]`）：`'0'` dynamic（跟随壁纸取色）/ `'1'` red … `'12'`
/// orange，共 13 档；档位顺序以 `main.dart` 的 `_seedColors` 为准。
const int kOnboardingThemeSettingIndex = 27;

/// 纯黑色模式（`settings[84]`）：`'0'` 关 / `'1'` 开；只在深色模式下才生效。
const int kOnboardingPureBlackSettingIndex = 84;

/// 漫画块显示模式（`settings[44]`）：`'0'` 详细 / `'1'` 简略。
///
/// 注意该槽的真实值是**复合值** `'<显示模式>,<卡片大小>'`（默认 `'0,1.0'`，见
/// `base.dart` 默认设置与设置页「漫画块大小」滑块）：引导只改显示模式，落盘
/// 补丁必须拼回现有大小分量，否则会把用户的卡片大小重置成默认。页面侧由
/// `_comicTileDisplayModePatchValue` 负责保留。
const int kOnboardingComicTileDisplayModeSettingIndex = 44;

/// 漫画列表显示方式（`settings[25]`，`'0'` 连续 / `'1'` 分页）。
const int kOnboardingComicsListModeSettingIndex = comicsListModeSettingIndex;

/// App 字号（18 计划新布局 207；`0`..`4`，解析见 `resolveAppTextScale`）。
///
/// 引导外观步的**最后一项**（用户第二轮明确要求保留，见上面整体说明）。
const int kOnboardingAppTextScaleSettingIndex = appTextScaleSettingIndex;

/// 首启分流的目标页（不含具体 Widget，映射在页面层，见文件头说明）。
enum StartupDestination {
  /// 应用锁验证页。
  auth,

  /// 未完成引导时的引导页。
  onboarding,

  /// 应用主页。
  main,
}

/// 首启分流（**锁在前**）：应用锁 → 未完成引导 → 主页。
///
/// ## 为什么锁在前
///
/// 应用锁是「打开 App 前的隐私门」，必须在任何内容（包括引导页里的品牌与
/// 使用说明）出现前完成验证；这也保持现有启动行为（`home:` 原本就是
/// `settings[13] == '1' ? AuthPage : MainPage`）。
///
/// ## [appLockSatisfied] 为什么存在（调研 §4.4-⑤）
///
/// [kStartupAppLockSettingIndex] 的语义是「**回到前台**强制重新验证」，不是
/// 「永久锁死」：`AuthPage` 首次解锁成功后它仍然是 `'1'`，若首解落点再按同一
/// 判据分一次流，就会又落回 `AuthPage`（死循环）。但首解后**必须补判引导**，
/// 否则开了应用锁的用户永远看不到引导。因此首解后调用本函数必须传
/// `appLockSatisfied: true`：跳过锁分支，只判引导。
StartupDestination resolveStartupHome(
  List<String> settings, {
  bool appLockSatisfied = false,
}) {
  if (!appLockSatisfied && _isAppLockEnabled(settings)) {
    return StartupDestination.auth;
  }
  if (!isOnboardingCompleted(settings)) {
    return StartupDestination.onboarding;
  }
  return StartupDestination.main;
}

bool _isAppLockEnabled(List<String> settings) {
  return settings.length > kStartupAppLockSettingIndex &&
      settings[kStartupAppLockSettingIndex] == '1';
}

/// 引导页的受控草稿：只保存用户**主动点选**的偏好，不直接写
/// `appdata.settings`。
///
/// ## 为什么要有草稿（调研 §4.3 的核心改造）
///
/// 原项目引导第 3~6 步是「每点一下就直写全局 settings 并立刻落盘」，中途退出
/// 不会回滚已改设置。本实现让整段引导只改本地草稿；完成动作里把「草稿 +
/// 完成标记」合并成**一次**补丁提交，未点选的项不进入补丁（落盘的就是用户
/// 现有的默认值），因此「一路继续」和「精心配置」走的是同一条提交路径。
class OnboardingDraft {
  /// 用户主动选择过的槽位 → 值。
  final Map<int, String> _selections = <int, String>{};

  /// [settingIndex] 上用户主动选择的值；没选过返回 `null`（调用方回落到当前值）。
  String? selectionOf(int settingIndex) => _selections[settingIndex];

  /// 记下用户的选择：只改草稿，不落盘。
  void select(int settingIndex, String value) {
    _selections[settingIndex] = value;
  }

  /// 生成完成动作的**一次**提交补丁：已选偏好 + 完成标记。
  ///
  /// 返回新 Map：调用方之后继续改草稿，不会影响已经交给提交入口的内容。
  Map<int, String> toSettingPatch() {
    return <int, String>{
      ..._selections,
      kOnboardingCompletedSettingIndex: kOnboardingCompletedValue,
    };
  }
}

/// 一次落盘「引导草稿 + 完成标记」；失败抛 `SettingsCommitException`。
///
/// ## 为什么必须「先落盘、后导航」（原项目坑①）
///
/// 原项目把完成标记写在 `MainPage.initState`：「完成」按钮只负责导航，用户
/// 中途退出/杀进程就永远写不到标记，下次重看整段引导。本实现必须在完成动作里
/// **先 await 提交成功**，调用方确认成功后才 `App.offAll` 进主页；失败要提示
/// 重试并留在引导页——不能「点了就直接开始」，否则用户以为已完成、下次又来。
///
/// ## 为什么走 `commitPatch` 而不是 `updateSettings`
///
/// `updateSettings` 是「整份 live 快照 vs 已发布基线」的差量入口：草稿得先
/// 写进 live 再提交，一旦落盘失败，live 里会留下「标记已完成」的脏状态
/// （pending 差量还可能在之后某次成功提交时被顺手写盘）。`commitPatch` 在
/// 协调器队列内与最新磁盘权威合并、只写本次涉及的槽，**成功才发布 live**，
/// 正好是「先落盘、后导航」需要的语义（调研 §4.2 / §4.3）。
///
/// 失败时磁盘与 live 都不会出现本次补丁（协调器只回滚本次槽），调用方据此
/// 提示重试即可；布局被永久阻断等不可重试错误也走同一条抛错路径。
///
/// 这里额外拒绝越界下标与版本槽 [kSettingsLayoutVersionSlot]：版本槽只有布局
/// 迁移模块能写，引导补丁一旦写脏它，下次启动会命中「布局无法判读」永久阻断。
Future<void> commitOnboardingSettings(Map<int, String> settingPatch) {
  for (final slot in settingPatch.keys) {
    if (slot < 0 || slot >= kSettingsLayoutVersionSlot) {
      throw ArgumentError.value(
        slot,
        'settingPatch',
        '引导补丁不得写版本槽 $kSettingsLayoutVersionSlot 或越界下标',
      );
    }
  }
  return appdata.settingsCommit.commitPatch(
    settingPatch,
    reason: 'onboarding',
  );
}
