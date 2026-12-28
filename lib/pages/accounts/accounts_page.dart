import 'dart:async';

import 'package:flutter/material.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/settings_bridge.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/components/animated_segmented_control.dart';
import 'package:picakeep/components/circular_iot_toggle.dart';
import 'package:picakeep/components/source_actions.dart';
import 'package:picakeep/components/source_entry.dart';
import 'package:picakeep/components/source_settings_list.dart';
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/foundation/custom_source_order.dart';
import 'package:picakeep/foundation/explore/explore_snapshot_store.dart';
import 'package:picakeep/network/eh_network/eh_site.dart';
import 'package:picakeep/pages/settings/comic_sources_settings.dart';
import 'package:picakeep/pages/settings/custom_source_order_page.dart';
import 'package:picakeep/tools/translations.dart';

import 'account_mode_controller.dart';
import 'account_operation_scope.dart';
import 'login_page.dart';

/// 这个源的账号区是否该按「已登录」显示。
///
/// ## 为什么不能只看 `ComicSource.isLoggedIn`
///
/// `isLoggedIn` 只读 `data['token']`（`comic_source.dart:631`），而 JS 源有两份
/// 存储：源的登录态在 `js_sources/<key>.data` 的 `account` 键里（源自己的
/// `isLogged()` 也是看它），`token` 只是本仓镜像的登录标记。
///
/// 源自己登上一次（或从 venera 导入时带着已登录的 `.data`）之后，`token` 镜像
/// 可能并不存在。此时只看 `token` 会得到「未登录 + 退出登录」并存——用户看到
/// 一条"登录"、一条"退出登录"，既不知道点了会怎样，也没法解释。这里把 JS 源
/// 的源侧登录态也算进来，只改**显示口径**，不动 `isLoggedIn` 本身（它还被
/// 下载、收藏、探索等十几处当作"账号身份"判据，改它会波及那些链路）。
bool _accountLoggedIn(ComicSource source) {
  if (source.isLoggedIn) return true;
  final jsKey = jsKeyOfSourceKey(source.key);
  if (jsKey == null) return false;
  // 源的实例数据里 `account` 有值 = 源自己认为登着（`isLogged()` 同一判据）。
  // 网页登录（`loginWithWebview`）的凭据在 CookieJar 里，源的实例数据里没有
  // `account` 键，这种情况本仓会镜像写入 `token`，已被上面的分支覆盖——所以
  // 这里不再额外放宽，避免在没把握时宣称"已登录"。
  return JsSources.dataOf(jsKey)['account'] != null;
}

/// 这个源是不是**内置源**（账号页的分组判据）。
///
/// ## 判据是「不是自定源」，而不是「在 builtIn 清单里」
///
/// 产品语义上「内置 / 自定」确实互斥，但落到代码上要挑一个**能覆盖全部真实数据**的
/// 判据：
///
/// - `ComicSource.builtIn` 只列出 6 个内置源。它作为"是不是内置源"的白名单是对的，
///   但作为"是不是自定源"的黑名单就**不全**：测试与部分宿主会往 `ComicSource.sources`
///   里塞匿名源（`ComicSource.named(...)`，key 随便起），这些源既不在白名单里、
///   也不是 JS 源，按"不在白名单 = 自定源"分就会进入自定源组——而它们既没有安装
///   索引（版本徽章显示「未装载」）、也没有 JS 设置协议，形状与真正的自定源不一样。
/// - JS 源有唯一可靠的标记：key 前缀 `custom_js_`（[jsKeyOfSourceKey] 就是按它判的）。
///
/// 所以这里反过来判：**以 `custom_js_` 开头的才是自定源，其余一律按内置源（账号块）
/// 处理**。这个口径下：
///
/// - 6 个真内置源 → 账号块（正确）；
/// - JS 自定源 → 完整源块（正确，这是用户 2026-12-10 要求的）；
/// - 匿名/测试源 → 账号块（等于改动前的行为，既有测试与调试入口都不受影响）。
///
/// ⚠️ 以后如果引入"非 JS 的第三方源"（声明式源的账号区就要进账号页），必须回来把
/// 这里改成显式白名单，否则它会落进账号块、拿不到版本徽章与设置项。
bool _isBuiltInSource(ComicSource source) => jsKeyOfSourceKey(source.key) == null;

/// 账号页里每一行（列表项）的种类。
///
/// ## 为什么要有这张"行清单"
///
/// 账号页现在有三块内容：本地/NAS 分段控件、**内置源**分组、**自定源**分组。列表
/// 是懒加载的，而 `itemExtentBuilder` / `itemBuilder` 只按**下标**取值——它们不知道
/// 第 5 行是什么。所以页面先把"这一帧要画哪几行"算成一维清单，下标与清单下标一一
/// 对应：行高、行 widget、`findChildIndexCallback` 三处都只看这张清单，不可能错位。
sealed class _AccountRow {
  const _AccountRow();
}

/// 本地 / NAS 分段控件。
final class _ModeRow extends _AccountRow {
  const _ModeRow();
}

/// 分组标题（「内置源」/「自定源（N）」）。
final class _GroupRow extends _AccountRow {
  const _GroupRow({required this.label, this.count, this.onSort});

  final String label;
  final int? count;

  /// 标题右侧排序按钮的回调；只有「自定源」组有（108 计划）。
  final VoidCallback? onSort;
}

/// 一个内置源（[_AccountSourceTile]：账号块）。
final class _BuiltInRow extends _AccountRow {
  const _BuiltInRow(this.source);

  final ComicSource source;
}

/// 一个自定源（[_CustomSourceTile]：完整套用漫画源页样式）。
final class _CustomRow extends _AccountRow {
  const _CustomRow(this.source);

  final ComicSource source;
}

/// 空态提示（一个可登录的源都没有时占一行）。
final class _EmptyRow extends _AccountRow {
  const _EmptyRow();
}

/// 自定源一行的**估算**高度。
///
/// ## 为什么自定源要用"估算"而不是"固定"
///
/// 自定源这一块是「漫画源页完整样式」：标题行在不同宽度 / 字号下可能是单行 56，
/// 也可能是降级双行 96–104（判据与漫画源页**完全共用**），下面还要展开「登录」一行
/// 与源自己声明的若干设置项——数量由源决定，不可能事先算准。
///
/// 上一版为了彻底消除「上滑弹回」把每行钉死为 106dp，代价是内容被压在行内滚动框里。
/// 用户现在要的是"完整样式 + 设置项直接展开"，行高只能跟随内容。所以这里换了一条
/// **不依赖行高**的防弹回手段（见 `_AccountsPageState.didChangeScrollMetrics`：
/// 内容尺寸变化时按「当前锚定行 + 行内偏移」重新定位，总高度变多少都不推走用户的
/// 位置）。`itemExtentBuilder` 只承担**估算**：它让惰性列表在"还没布局到的行"
/// 上有一个合理长度，滚动条长度与 `maxScrollExtent` 从一开始就接近真实值。
///
/// ⚠️ 这个数**不参与任何内容裁剪**：行里没有"超出就滚动"的容器（上一版的
/// `SingleChildScrollView` 正是把设置项压进 69dp 小窗的元凶）。估少了只会让第一帧
/// 的总长度稍短，第二帧起就被实测值纠正。
///
/// 56 = 单行标题行高度；144 = 保守估计的"登录一行（约 56）+ 两三条设置项"。
const double _kCustomRowExtentEstimate = 56 + 144 + 1;
/// 内置源一行的标题行高度（折叠 / 展开两态相同）。
///
/// 标题行里最高的是 EH 的表里站切换（32dp），上下各 4dp 即 40dp；20sp 源名在其中
/// 垂直居中。旧实现是 36（上下各 2dp）——多出来的 4dp 给了左侧新增的
/// 「内置源」方形图标位（[BuiltInSourceMark]），它比一行小字更需要垂直呼吸。
///
/// 整行是展开 / 折叠的点击区（[InkWell] 包住它），所以这个高度同时是点击区高度。
const double _kBuiltInRowTitleExtent = 40;

/// 内置源一行在**折叠**态的总高度：标题行 + 分隔线 1dp。
///
/// 折叠态**不构建**正文（不是高度为 0 的空壳，见 `_AccountSourceTileState.build`），
/// 所以这个值是精确值，不是估算。它有两个作用：
/// 1. 账号页默认折叠，一屏能扫过所有源的登录态（见 `_AccountsPageState._expandedBuiltIns`）；
/// 2. 折叠行的 extent 恒定，资料异步到达不会改变列表总高度——92 号计划那条
///    「上滑弹回」的触发器在内置源上彻底消失（正文没进树，自然没有高度变化）。
const double _kBuiltInRowCollapsedExtent = _kBuiltInRowTitleExtent + 1;

/// 内置源行在**展开**态的正文高度**估算**（只给 `_rowExtent` 的行锚定用）。
///
/// 展开态正文按内容自然撑开：资料条数由源决定，重登 / 退出行有无也不固定，
/// 不可能事先算准。这里取「一条资料 + 重登 + 退出」的量级，只用于把视口首行
/// 反查到正确的行号。它**不参与布局**，估多估少都不会裁剪内容。
const double _kBuiltInRowBodyExtentEstimate = 200;

/// 内置源行展开态的总高度估算：标题行 + 正文估算 + 分隔线 1dp。
const double _kBuiltInRowExpandedExtentEstimate =
    _kBuiltInRowTitleExtent + _kBuiltInRowBodyExtentEstimate + 1;

/// 内置源正文展开 / 折叠的尺寸动画时长。
///
/// 只做「尺寸过渡」，不改布局结果；系统开启「减少动态效果」时用 [Duration.zero]
/// 直接跳终态（见 `_expandDuration`）。
const Duration _kBuiltInExpandDuration = Duration(milliseconds: 180);

/// 正文区内部的上下留白。
const double _kAccountBodyPadding = 4;

/// 账号页正文区的图标尺寸。
const double _kAccountBodyIconSize = 20;

/// 本地 / NAS 分段控件一行的高度（控件 34 + 下方 8dp 间距）。
const double _kModeRowExtent = 34 + 8;

/// 分组标题一行的高度。
///
/// `SourceSectionHeader` 自带 `fromLTRB(16, 20, 16, 4)` 的留白，13 号正文行高约
/// 18，合计约 42；取 44 留 2dp 余量（文字在行内贴顶放置，多出来的 2dp 落在下方）。
///
/// 自定源组的标题右侧多一个 40dp 排序按钮（108 计划），该形态是
/// `fromLTRB(16, 8, 4, 4)` + 40dp 行高 = 52dp。两种形态都按这里**估算**：
/// `_rowExtent` 只用于内容变化后的行锚定，差一行内的几 dp 不会影响阅读位置，
/// 但改标题组件尺寸时仍必须同步这个数（否则锚点会偏）。
const double _kGroupHeaderExtent = 52;

/// 空态提示一行的高度（`top: 80` 留白 + 一行常规字高）。
const double _kEmptyRowExtent = 80 + 20;

/// 账号页可被测试与外部稳定定位的几个 Key。
///
/// 为什么用 Key 而不是暴露私有类型：本文件的行分组、加载占位都是私有类，测试无法
/// 按类型查找；而滚动位置是否稳定必须逐帧断言，需要一个**稳定**的锚点。Key 挂在
/// 真正决定高度的盒子上，量到的就是用户看到的那块区域。
abstract final class AccountsPageKeys {
  /// 外层源列表。
  static const Key list = ValueKey<String>('accounts-source-list');

  /// 单个源分组在列表里的行（内置源：标题 + 可展开正文；自定源：完整源块）。
  static Key row(String sourceKey) => ValueKey<String>('accounts-row-$sourceKey');

  /// 内置源行的**标题行**（也就是展开 / 折叠的点击区）。
  ///
  /// 与 [row] 的分工：[row] 是列表行级的稳定锚点，本 Key 是"点哪里会展开"的
  /// 精确对象——测试点它不会误点到行内的 EH 表里站切换。
  static Key title(String sourceKey) =>
      ValueKey<String>('accounts-title-$sourceKey');

  /// 内置源行的展开指示箭头（`AnimatedRotation`，读 `turns` 可断言旋转状态）。
  static Key expandIndicator(String sourceKey) =>
      ValueKey<String>('accounts-expand-$sourceKey');

  /// 内置源分组的正文区。**只有展开态才存在**：折叠态不构建正文。
  static Key body(String sourceKey) =>
      ValueKey<String>('accounts-body-$sourceKey');

  /// 内置源的资料加载占位块。
  static Key loading(String sourceKey) =>
      ValueKey<String>('accounts-loading-$sourceKey');

  /// 自定源整块（标题行 + 登录行 + 设置项 + 尾部分隔线）。
  ///
  /// 与 [row] 的分工：[row] 是列表行级的稳定锚点，[block] 是"这一行到底多高"的
  /// 实测对象——自定源行高随内容变化，滚动稳定性测试需要它。
  static Key block(String sourceKey) =>
      ValueKey<String>('accounts-custom-block-$sourceKey');

  /// 「内置源」分组标题。
  static const Key builtInGroupHeader =
      ValueKey<String>('accounts-group-builtin');

  /// 「自定源」分组标题。
  static const Key customGroupHeader =
      ValueKey<String>('accounts-group-custom');
}

class AccountsPage extends StatefulWidget {
  const AccountsPage({super.key, this.onClose});

  /// 作为账号容器根页面时用于关闭整个容器；为 null 时按普通路由返回
  /// （保留 `AccountsPage()` 直接 push 的既有用法）。
  final VoidCallback? onClose;

  @override
  State<AccountsPage> createState() => _AccountsPageState();
}

class _AccountsPageState extends State<AccountsPage> {
  final _modeController = AccountModeController.instance;
  bool _loadingMode = true;
  bool _savingMode = false;

  /// 自定源「编辑 / 更新 / 删除 / 启用」四个动作的实现。
  ///
  /// 与「设置 → 漫画源」页用的是**同一个类**（`components/source_actions.dart`），
  /// 所以三按钮不是"画出来点不动的装饰"：确认文案、二次确认、「不再提示」的读写、
  /// 更新前的 key 校验、删除后摘掉注册，全走那一份代码。本页只负责把它接回自己的
  /// 提示与重画。
  late final SourceActions _sourceActions = SourceActions(
    // 账号页没有页面级忙碌态：每次动作只影响它自己那一块（开关有本块自己的
    // `_togglePending`），删除 / 更新由动作层的确认框与 `perform` 兜住重复点击。
    onBusyChanged: null,  // 见上：本页没有页面级忙碌态
    onMessage: _showMessage,
    // 自定源的动作会让列表内容变化（删除少一行、更新后版本号变了、开关状态变了），
    // 重画一次即可——行清单在 `build` 里按最新的源集合重算。
    onChanged: () {
      if (mounted) setState(() {});
    },
  );

  /// 账号页只列出**有账号能力**且应显示的源。
  /// R18 内置源开关关闭时，其账号入口与登录态一并隐藏（数据本身不删除）。
  Iterable<ComicSource> get _accountSources => ComicSource.sources
      .where((source) => source.account != null && source.isListed);

  /// 列表内边距：左右留白交给各组自己的内边距，源分组才能做到
  /// "标题 + 行 + 分隔线"的扁平结构。
  static const EdgeInsets _listPadding = EdgeInsets.symmetric(vertical: 16);

  /// 当前这一帧的行清单（[build] 里算好，`itemExtentBuilder` / `itemBuilder` /
  /// `findChildIndexCallback` 三处共用）。
  List<_AccountRow> _rows = const <_AccountRow>[];

  /// 上一帧的滚动指标，供 [didChangeScrollMetrics] 判断"内容尺寸是不是变了"。
  ScrollMetrics? _lastMetrics;

  /// 正文区当前处于展开状态的内置源（按 `source.key` 记）。
  ///
  /// ## 为什么状态住在页面级，而不是行自己的 State
  ///
  /// 两个理由：
  /// 1. 展开状态要参与 [_rowExtent] 的行高估算——那个函数在页面级、按行清单取值，
  ///    读不到子行 State；
  /// 2. 列表是懒加载的，行滚出 `cacheExtent` 之后 State 会被回收。状态住在行里时，
  ///    「展开一个源 → 往下滚十几行 → 滚回来」会变回折叠，用户会以为操作丢了。
  ///
  /// ## 为什么默认折叠
  ///
  /// 账号页的首要任务是「一眼扫过所有源的登录态」：内置源 6 个 + 自定源可能几十个，
  /// 全部展开会把列表拉得很长，反而找不到要看的那一个。资料 / 重登 / 退出这些详情
  /// 点一下标题行即可展开；不强制手风琴，允许同时展开多个（用户可能要比对两个账号）。
  final Set<String> _expandedBuiltIns = <String>{};

  /// 切换某个内置源正文区的展开状态。
  ///
  /// 只改状态、**不动滚动位置**：展开发生在用户点的那一行上，该行行顶以上的内容
  /// 没有任何变化，列表的 `pixels` 不需要重设——这也是「展开 / 折叠不弹回」的前提。
  void _toggleBuiltInExpanded(String sourceKey) {
    setState(() {
      if (!_expandedBuiltIns.remove(sourceKey)) {
        _expandedBuiltIns.add(sourceKey);
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _sourceActions.loadConfirmSkipped();
    _loadMode();
    // 自定源入口行要显示版本徽章（与漫画源页同一来源）；内置源的徽章用应用版本，
    // 读不到时留空（见 `comic_sources_settings.dart` 的 `packageVersion`）。
    unawaited(primePackageVersion().then((_) {
      if (mounted) setState(() {});
    }));
  }

  Future<void> _loadMode() async {
    try {
      await _modeController.load();
    } catch (error) {
      if (mounted) _modeError(error);
    } finally {
      if (mounted) setState(() => _loadingMode = false);
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  void _modeError(Object error) => ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('保存失败：@error'.tlParams({'error': '$error'}))),
      );

  Future<void> _setMode(AccountStorageMode mode) async {
    if (_loadingMode || _savingMode) return;
    if (mode == AccountStorageMode.nas) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('NAS 账号管理暂未接入'.tl)),
        );
      }
      return;
    }
    setState(() => _savingMode = true);
    try {
      await _modeController.save(mode);
    } catch (error) {
      if (mounted) _modeError(error);
    } finally {
      if (mounted) setState(() => _savingMode = false);
    }
  }

  /// 当前这一帧要画的行。
  ///
  /// 顺序固定：分段控件 → 「内置源」标题 + 各内置源 → 「自定源（N）」标题 + 各自定源。
  ///
  /// ## 两类源是怎么"明确分隔"的（2026-12-10 用户要求）
  ///
  /// 靠两样东西，都在 [SourceSectionHeader] 里：
  ///
  /// 1. 上方的 20dp 留白 + 13 号浅色小字——它与源行里的「名字 + 版本徽章」一眼可分，
  ///    用户不会把分组标题当成又一个源；
  /// 2. 两类源的入口行**形态本身就不同**：内置源行是"名字 + 已登录状态 + 资料/动作"
  ///    的账号块，自定源行是"名字 + 版本徽章 + 开关 + 三按钮"的源块，名字左边还有
  ///    一个 [BuiltInSourceMark] 方形图标位——`列表中每一条属于哪一组`不需要回头看
  ///    标题。
  ///
  /// 不再额外叠 `SettingsSectionDivider`：那是设置页里"分区与分区"之间的主分割线，
  /// 叠在这里会让两个分组看起来像两个页面。
  List<_AccountRow> _buildRows(List<ComicSource> sources) {
    final builtIn = <ComicSource>[];
    final custom = <ComicSource>[];
    for (final source in sources) {
      (_isBuiltInSource(source) ? builtIn : custom).add(source);
    }
    // 自定源按用户保存的顺序显示（108 计划）。全局注册表已排过一遍，这里再过
    // 一遍是**防御**（与漫画源页同一做法）：挡住注册表之外的注册路径，保证两页
    // 的顺序不可能不一致。`apply` 只重排 `custom_js_*`，匿名/声明式源位置不动。
    final orderedCustom = CustomSourceOrder.apply(
      custom,
      (source) => jsKeyOfSourceKey(source.key),
    );
    final rows = <_AccountRow>[const _ModeRow()];
    if (sources.isEmpty) {
      rows.add(const _EmptyRow());
      return rows;
    }
    // 内置源组：R18 源被隐藏时整组不画（标题也不画），不制造一个空标题。
    if (builtIn.isNotEmpty) {
      rows.add(const _GroupRow(label: '内置源'));
      rows.addAll(builtIn.map(_BuiltInRow.new));
    }
    // 自定源组：标题带数量（"我装了多少个源"本身就是用户要的信息）。
    if (orderedCustom.isNotEmpty) {
      rows.add(_GroupRow(
        label: '自定源',
        count: orderedCustom.length,
        // 排序按钮只挂在「自定源」标题右侧（用户配图位置，108 计划）。
        onSort: _openCustomSourceOrder,
      ));
      rows.addAll(orderedCustom.map(_CustomRow.new));
    }
    return rows;
  }

  /// 打开「排序自定源」页；返回后重画本页（顺序可能已变）。
  ///
  /// 与漫画源页打开的是**同一个页面**、读的是**同一份顺序**：两页任意一边排序，
  /// 另一边返回时都会按新顺序重排。
  Future<void> _openCustomSourceOrder() async {
    await Navigator.push(
      context,
      AppPageRoute(builder: (_) => const CustomSourceOrderPage()),
    );
    if (mounted) setState(() {});
  }

  /// 第 [index] 行的**估算**高度（`didChangeScrollMetrics` 反查行位置时用）。
  ///
  /// ## 为什么需要估算，以及它为什么不必精确
  ///
  /// 列表不再用 `itemExtentBuilder`（那会把行高钉死、裁掉内容），于是每一行的真实
  /// 高度只有布局完才知道。而"内容尺寸变了以后，用户看的是第几行、在行内滚了多少"
  /// 这个问题必须在**布局之前**回答——所以按"行种类"给一个估算值来反查。
  ///
  /// 估算不准时影响的是：行锚定会落在相邻的某一行上（最多差一行），用户的阅读位置
  /// 仍然被保持住，只是锚点可能不是视觉上最正的那一行。这比"整个视野平移一格"
  /// 好得多，也是不做测量就无法避免的误差。
  ///
  /// 分段控件、分组标题、**折叠态**的内置源行是固定高度（精确值）；**展开态**的
  /// 内置源行与自定源行只能估算——正文 / 设置项的高度随内容变化。估算只用于
  /// 「反查到哪一行」：`didChangeScrollMetrics` 用同一个函数重算锚定行起点，
  /// 因此估算误差不会把滚动位置推走，它只影响锚到了哪一行。
  double? _rowExtent(int index, List<_AccountRow> rows) {
    if (index < 0 || index >= rows.length) return null;
    return switch (rows[index]) {
      _ModeRow() => _kModeRowExtent,
      _GroupRow() => _kGroupHeaderExtent,
      // 折叠态不构建正文，是精确的 41；展开态正文随内容变，用估算值。
      _BuiltInRow(:final source) => _expandedBuiltIns.contains(source.key)
          ? _kBuiltInRowExpandedExtentEstimate
          : _kBuiltInRowCollapsedExtent,
      _CustomRow() => _kCustomRowExtentEstimate,
      _EmptyRow() => _kEmptyRowExtent,
    };
  }

  /// 让列表在「行清单变化」时仍能把已有孩子认回同一行。
  ///
  /// 为什么需要：每行都带 `ValueKey(source.key)`，而懒加载列表在源集合变化后
  /// 必须靠它把老的 element 映射回新下标；不提供映射时 Flutter 只能按序号猜，
  /// 一旦下标错位（例如第一个源被隐藏、或新插入一个分组标题），行的 State（含在途
  /// 的资料加载）就会串到别的源上。
  int? _findChildIndex(Key key, List<_AccountRow> rows) {
    if (key is! ValueKey<String>) return null;
    final sourceKey = key.value;
    for (var i = 0; i < rows.length; i++) {
      final source = switch (rows[i]) {
        _BuiltInRow(:final source) => source,
        _CustomRow(:final source) => source,
        _ => null,
      };
      if (source != null && source.key == sourceKey) return i;
    }
    return null;
  }

  /// 内容尺寸因为异步变化而改变时，把用户**正在看的行**钉回原来的屏幕位置。
  ///
  /// ## 这是"上滑弹回"的最终防线（2026-12-10 重做）
  ///
  /// 旧实现（92 号计划）靠"每行固定高度"从根上消除弹回，代价是内容被压进行内
  /// 滚动框。用户现在要求自定源按漫画源页样式**完整展开**，行高只能跟内容走，
  /// 于是必须换一条不依赖行高的防线。
  ///
  /// ## 弹回的机制
  ///
  /// Flutter 默认的 `RangeMaintainingScrollPhysics.adjustPositionForNewDimensions`
  /// 只在**总高度缩小**时把 `pixels` 夹回新的 `maxScrollExtent`（源码
  /// `scroll_physics.dart` 的 `clampDouble` 分支）。账号页里有三类异步高度变化：
  ///
  /// - 内置源：资料加载完成后正文区内容变了（正文区定高，行高不变）；
  /// - 自定源：登录态翻转让「登录 >」行换成资料行、设置项落盘后下拉框文本从
  ///   "默认"变成具体值、`SourceSettingsList` 展开 callback 项；
  /// - 自定源：删除 / 更新源后整个列表变短。
  ///
  /// 变化发生在**视口之上**时，`pixels` 不变 = 视野整体平移一格，观感正是
  /// 用户描述过的「一往上滑就回到原位」。所以这里在"总高度真的变了"的那一帧，
  /// 按行反查当前视口第一行、把它在行内的相对偏移与滚动偏移对齐，重设 `pixels`：
  /// 行内容整体移动多少，`pixels` 就补多少，锚定的那一行仍停在屏幕同一位置。
  ///
  /// ## 为什么不用 `correctForNewDimensions` 自定义 physics
  ///
  /// 那需要在 `Scrollable` 里换一个 `StatefulWidget`（自定义 physics 的页面），
  /// 而本回调拿到的 `ScrollMetricsNotification` 正好在同一帧的布局后触发，语义更
  /// 直接、也不需要改 `Scrollable` 的构造；代价是"只处理一次"（`_lastMetrics`
  /// 立即更新），用户自己的滚动永远不会被它拦截。
  void didChangeScrollMetrics(ScrollMetricsNotification notification) {
    // 只处理本列表自己的指标（嵌套滚动视图的通知会冒泡上来）。
    if (notification.depth != 0) return;
    final metrics = notification.metrics;
    final previous = _lastMetrics;
    _lastMetrics = metrics;
    if (previous == null) return;
    // 尺寸没变 = 普通滚动或什么都没发生，交给默认行为。
    if ((previous.maxScrollExtent - metrics.maxScrollExtent).abs() < 0.5) return;
    // 视口尺寸变化（旋转 / 分屏 / 键盘）交给系统处理，行锚定反而会打架。
    if ((previous.viewportDimension - metrics.viewportDimension).abs() > 0.5) {
      return;
    }
    // 贴底回弹中：让物理自己收尾，别打断动画。
    if (metrics.pixels > metrics.maxScrollExtent - 0.5) return;
    // ⚠️ 不能用 `Scrollable.maybeOf(context)`：本方法挂在**页面**的 State 上，而那个
    // context 在 `ListView`/`Scrollable` **之上**，`Scrollable.of` 只向上找，永远拿不到。
    // 也不需要它：`notification.context`（`ScrollMetricsNotification.context`）指向的
    // 正是发出通知的 `Scrollable`，从它往下取 `ScrollableState` 就是本列表。
    final position = notification.context
        .findAncestorStateOfType<ScrollableState>()
        ?.position;
    if (position == null || !position.hasPixels) return;
    // 视口第一行 + 它内部已经滚过多少。
    var rowStart = 0.0;
    _AccountRow? anchorRow;
    var offsetInside = 0.0;
    for (var i = 0; i < _rows.length; i++) {
      final extent = _rowExtent(i, _rows);
      if (extent == null) break;
      if (metrics.pixels < rowStart + extent) {
        anchorRow = _rows[i];
        offsetInside = metrics.pixels - rowStart;
        break;
      }
      rowStart += extent;
    }
    if (anchorRow == null) return;
    // 锚定行在**新**布局里的起点：用同一个估算函数重算（行清单与拍平布局是同一
    // 份数据源，两者可以逐行对上）。
    var newRowStart = 0.0;
    for (var i = 0; i < _rows.length; i++) {
      if (identical(_rows[i], anchorRow)) break;
      final extent = _rowExtent(i, _rows);
      if (extent == null) return;
      newRowStart += extent;
    }
    final target = newRowStart + offsetInside;
    // 不能越过新的边界。
    final clamped = target.clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if ((clamped - position.pixels).abs() < 0.5) return;
    position.jumpTo(clamped.toDouble());
  }

  @override
  Widget build(BuildContext context) {
    final sources = _accountSources.toList(growable: false);
    _rows = _buildRows(sources);
    // 滚动位置兜底：内容尺寸变化时把用户"正在看的那一行"钉回原屏幕位置。
    //
    // ⚠️ 必须包在 **Scaffold 外面**，不能只包 `ListView`：`NotificationListener`
    // 直接顶着列表时，列表的命中路径里少一级普通 RenderBox，实测会出现
    // 「向下滑能滚、向上滑完全无响应」——那正是用户报的"一向上滑就弹回原位"。
    // 包整个 Scaffold 之后命中路径与普通页面一致，手势与滚动都正常。
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (notification) {
        didChangeScrollMetrics(notification);
        // 只做副作用，不吞掉通知（其它监听者仍然收得到）。
        return false;
      },
      child: Scaffold(
        appBar: AppBar(
          leading: BackButton(
            onPressed: () {
              final onClose = widget.onClose;
              if (onClose != null) {
                // 账号容器根页面：返回关闭整个容器。
                onClose();
              } else {
                Navigator.of(context).maybePop();
              }
            },
          ),
          title: Text('账号管理'.tl),
        ),
        body: ListView.builder(
          key: AccountsPageKeys.list,
          padding: _listPadding,
          // 懒加载：一次只建视口附近的几行。旧实现一次性构造全部源分组，进页
          // 瞬间每个源都在 initState 里发一次资料请求（装了 30+ 个源的机器上是
          // 30 路并发），也正是这些迟到结果造成的高度变化。
          itemCount: _rows.length,
          findChildIndexCallback: (key) => _findChildIndex(key, _rows),
          // ⚠️ **不能**用 `itemExtentBuilder`：它给出的高度是**强制**约束
          // （`constraints.asBoxConstraints(minExtent, maxExtent)`），行内容比它
          // 高就会被裁掉、比它矮就会留下一段空白。上一版正是靠它把每行钉死为
          // 106dp，才不得不把内容塞进行内滚动小窗。
          //
          // 现在行高由内容自己决定（自定源要"设置项直接展开"），防弹回交给
          // `didChangeScrollMetrics` 的行锚定。代价是列表对"还没布局到的行"只能
          // 按平均高度估算总长度——这正是弹回机制在意的那个量，所以内容一变
          // 就必须立刻把用户的阅读位置钉回去，见该方法。
          itemBuilder: (context, index) => _buildRow(context, _rows[index]),
        ),
      ),
    );
  }

  Widget _buildRow(BuildContext context, _AccountRow row) => switch (row) {
        _ModeRow() => _buildModeRow(context),
        _GroupRow() => SizedBox(
            key: row.label == '内置源'
                ? AccountsPageKeys.builtInGroupHeader
                : AccountsPageKeys.customGroupHeader,
            child: Align(
              alignment: Alignment.topCenter,
              child: SourceSectionHeader(row.label,
                  count: row.count, onSort: row.onSort),
            ),
          ),
        _BuiltInRow() => _AccountSourceTile(
            // key 必须稳定：滚出视口再滚回来时，行的 State（含在途请求与
            // 「已展开」等交互状态）跟着同一个源走，而不是跟着行号走。
            key: AccountsPageKeys.row(row.source.key),
            source: row.source,
            // 展开状态住在页面级：行被列表回收后状态仍在，`_rowExtent` 也读得到
            // （见 `_expandedBuiltIns`）。
            expanded: _expandedBuiltIns.contains(row.source.key),
            onToggleExpanded: () => _toggleBuiltInExpanded(row.source.key),
          ),
        _CustomRow() => _CustomSourceTile(
            key: AccountsPageKeys.row(row.source.key),
            source: row.source,
            actions: _sourceActions,
            onChanged: () {
              if (mounted) setState(() {});
            },
          ),
        _EmptyRow() => Center(child: Text('暂无可登录的在线源'.tl)),
      };

  /// 本地 / NAS 分段控件（第 0 行）。
  Widget _buildModeRow(BuildContext context) => Padding(
        // 分段控件高度 34；行高 34+8，用 `topCenter` 让剩余 8dp 落到下方，
        // 等价于原来「控件 + SizedBox(8)」。
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Align(
          alignment: Alignment.topCenter,
          child: AnimatedSegmentedControl<AccountStorageMode>(
            segments: [
              AnimatedSegment(
                value: AccountStorageMode.local,
                label: '本地'.tl,
              ),
              const AnimatedSegment(
                value: AccountStorageMode.nas,
                label: 'NAS',
              ),
            ],
            selected: _modeController.mode,
            onChanged: _loadingMode || _savingMode ? null : _setMode,
            height: 34,
            fontSize: 12,
          ),
        ),
      );
}

/// 内置源一行：标题行（`[■] 名字 [已登录] [表里站] ▾`）+ **可展开**的正文区。
///
/// ## 与自定源行的区别（为什么内置源不套 [SourceEntryHeaderRow]）
///
/// 内置源在账号页要表达的是**账号状态**（已登录 / 未登录 / 用户名 / 表里站切换），
/// 而 [SourceEntryHeaderRow] 表达的是**源本身**（版本徽章 / 开关 / 编辑更新删除）。
/// 用户在账号页对内置源的诉求是"登录 / 退出 / 看资料"，给它塞一个启用开关与三个
/// 源管理按钮既不是它要的，也会把 40dp 的标题行撑成两行。
///
/// ## 行高：折叠态固定，展开态跟内容（2026-12-14 用户要求）
///
/// 旧实现把正文区**钉死 72dp**、内容超出在区内滚。用户原话：
/// 「内置源应该是现在这样但得有展开功能啊，你这样全部折叠了，我虽然能滑动一点，
/// 但太小了，因该有展开才对。……空白处可以展开」。
///
/// 所以现在是：
///
/// ```text
/// 折叠（默认）：[■] 名字 [已登录] [表|里] ▾            ← 41dp（标题 40 + 分隔线 1）
/// 展开（点标题行）：[■] 名字 [已登录] [表|里] ▴
///                   ┌ 资料 / 重登 / 退出（完整显示，自然高度）┐
///                   └────────────────────────────────────────┘  ← 高度跟随内容
/// ```
///
/// - 折叠态**不构建**正文（见 [build] 里的 `AnimatedSize`）——不是留 72dp 空壳，
///   所以折叠行的 extent 是精确的 41dp，资料异步到达不会改变列表高度；
/// - 展开态正文按内容自然撑开（正文由 `Column(min)` + `ListTile` 组成，可自适应），
///   行高随内容变化。防「上滑弹回」由页面级行锚定负责（见
///   `_AccountsPageState.didChangeScrollMetrics`），且**展开 / 折叠只发生在用户点的
///   那一行上**，该行行顶以上没有变化，滚动位置不需要也不应该被重设。
class _AccountSourceTile extends StatefulWidget {
  const _AccountSourceTile({
    super.key,
    required this.source,
    required this.expanded,
    required this.onToggleExpanded,
  });

  final ComicSource source;

  /// 正文区是否展开。状态由页面持有（见 `_AccountsPageState._expandedBuiltIns`）：
  /// 行被列表回收后状态不能丢，`_rowExtent` 的行高估算也需要读到它。
  final bool expanded;

  /// 点标题行时切换展开 / 折叠。
  final VoidCallback onToggleExpanded;

  @override
  State<_AccountSourceTile> createState() => _AccountSourceTileState();
}

class _AccountSourceTileState extends State<_AccountSourceTile> {
  Future<List<AccountInfoItem>>? _infoFuture;

  /// 上一次 `build` 时该源是否处于登录态。
  ///
  /// 为什么存它：登录/退出的**【加载中】**过渡帧（`_openLogin` / `_logout` 已把
  /// 门禁置忙、但磁盘上的登录标记还没变）不该让行内容整体换一套。旧实现每次都按
  /// 实时登录态渲染，于是一次登录会让这一行「登录行 → 资料占位 → 资料行」连跳两次。
  /// 折叠态下这只影响标题行的「已登录 / 未登录」，展开态下还会影响正文；保留它是
  /// 为了让过渡帧不闪烁、且与 [didUpdateWidget] 里跨源重建的语义保持一致。
  bool _lastLoggedIn = false;

  /// 非账号容器入口（取不到 Scope）时的页内退路，保证不因缺 Scope 崩溃。
  AccountOperationController? _ownOperations;
  AccountOperationController? _operations;
  int _revision = 0;
  bool _refreshRequested = false;
  bool _reloadScheduled = false;
  bool _opening = false;
  bool _savingSite = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final operations = AccountOperationScope.maybeOf(context) ??
        (_ownOperations ??= AccountOperationController());
    if (identical(_operations, operations)) return;
    _operations?.removeListener(_operationChanged);
    _operations = operations;
    _revision = operations.revisionOf(widget.source.key);
    operations.addListener(_operationChanged);
    _requestInfo();
  }

  @override
  void didUpdateWidget(covariant _AccountSourceTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.source, widget.source)) _requestInfo();
  }

  void _operationChanged() {
    if (!mounted) return;
    final revision = _operations!.revisionOf(widget.source.key);
    if (revision != _revision) {
      _revision = revision;
      _refreshRequested = true;
    }
    if (_refreshRequested) _requestInfo();
    setState(() {});
  }

  void _requestInfo() {
    _refreshRequested = true;
    if (_reloadScheduled) return;
    _reloadScheduled = true;
    scheduleMicrotask(() {
      _reloadScheduled = false;
      if (!mounted || _operations!.isBusy(widget.source.key)) return;
      _refreshRequested = false;
      _reloadInfo();
    });
  }

  @override
  void dispose() {
    _operations?.removeListener(_operationChanged);
    _ownOperations?.dispose();
    super.dispose();
  }

  void _reloadInfo() {
    final loader = widget.source.account?.infoItems;
    // 判据与 [build] 里的 `loggedIn` 同一口径（[_accountLoggedIn]）：只按
    // `token` 判会让 JS 源资料区永远为空，而它其实是已登录的。
    if (!_accountLoggedIn(widget.source) || loader == null) {
      setState(() {
        _infoFuture = Future.value(const <AccountInfoItem>[]);
      });
      return;
    }
    final future = _operations!.execute<List<AccountInfoItem>>(
      widget.source.key,
      () async {
        final res = await loader();
        if (res.error) throw StateError(res.errorMessageWithoutNull);
        return res.data;
      },
      operation: 'info',
    );
    // A synchronous loader failure can settle before the next frame attaches
    // FutureBuilder. Keep the original future (and error) for its error view.
    unawaited(future.then<void>((_) {}, onError: (Object _, StackTrace __) {}));
    setState(() {
      _infoFuture = future;
    });
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> _changeSite(String value) async {
    final normalized = value == '0' ? '0' : '1';
    // 与登录页同源归一：settings 越界按 '0'（表站）读，再交给 ehPublicSiteSelected。
    final settingsValue =
        appdata.settings.length > 20 ? appdata.settings[20] : '0';
    final current = ehPublicSiteSelected(settingsValue) ? '0' : '1';
    if (normalized == current || _savingSite) return;
    setState(() => _savingSite = true);
    try {
      await ComicSourcePreferences.save({20: normalized},
          sourceKey: 'ehentai');
      if (!mounted) return;
      setState(() {}); // 重画选中档 + 控件禁用状态
      _requestInfo(); // 重建 EhCookieManagementView（_values 是 late 字段）
    } catch (_) {
      if (!mounted) return;
      setState(() {});
      _showMessage('站点设置保存失败，请重试'.tl);
    } finally {
      if (mounted) setState(() => _savingSite = false);
    }
  }

  Future<void> _openLogin() async {
    if (_opening || _operations!.isBusy(widget.source.key)) return;
    final revision = _revision;
    setState(() => _opening = true);
    try {
      final account = widget.source.account;
      // 先问「这个源到底怎么登录」，再决定是开网页还是进登录表单。
      //
      // 为什么要 await 一次：老版本装的 JS 源索引里没有安装期登记的账号能力，
      // 只能在这一刻（用户已经点进来）为**这一个**源建引擎现探。这一步不在启动
      // 路径上；新装的源走索引快路径，这里是纯内存判断，不建引擎。
      // 探测失败时 resolveLoginCapability 内部回退成保守估计（`observed == false`），
      // 登录页据此只会说明「读不到」+ 给账号管理入口，不会按猜测画出账密表单。
      final capability = await account?.resolveLoginCapability();
      if (!mounted) return;
      // 若源提供了网页登录入口，优先走它。内置源的自定义登录页（ehentai /
      // nhentai / pixiv 的 Cookie 登录页）也由这里返回（account.onLogin）。
      //
      // ⚠️ JS 源不在这里分流：它们的网页登录只是登录页里的一行「通过网页登录」
      // （与 venera `_LoginPage` 一致），点「登录」应当**直接**看到表单页，而不是
      // 被一张网页先截住。判据是 `openWebviewLogin != null`——那正是 JS 源的登记
      // 方式；内置源的 `onLogin` 仍按上面的优先级直接打开。
      final openWebview = account != null && account.openWebviewLogin == null
          ? account.webviewLoginActionFor(capability)
          : null;
      if (openWebview != null) {
        // 返回 Future，await 它（登录页关闭）后再刷新账号信息区。
        await openWebview(context);
      } else {
        await Navigator.of(context).push<bool>(
          AppPageRoute(
            builder: (_) => LoginPage(
              source: widget.source,
              operations: _operations,
              loginCapability: capability,
            ),
          ),
        );
      }
    } catch (error) {
      if (mounted) _showMessage('$error');
    } finally {
      if (mounted) {
        setState(() => _opening = false);
        if (_revision == revision) _requestInfo();
        await ComicSourceCheckIn.instance.synchronize(sourceKey: widget.source.key);
      }
    }
  }

  Future<void> _logout() async {
    final logout = widget.source.account?.logout;
    if (logout == null) return;
    if (_operations!.isBusy(widget.source.key)) return;
    try {
      await _operations!.execute<void>(
          widget.source.key, () async => await logout(),
          operation: 'logout');
      ComicSource.notifyAvailabilityChanged(widget.source.key);
      // 身份已变：磁盘上该源的探索快照不再可信。判废由 contextDigest 兜底，
      // 这里清是为了不让上个账号的大快照无限堆积（磁盘卫生）。
      unawaited(
          ExploreSnapshotStore.instance.clearForSource(widget.source.key));
      await ComicSourceCheckIn.instance.synchronize(sourceKey: widget.source.key);
    } catch (error) {
      if (mounted) _showMessage('退出失败：@error'.tlParams({'error': '$error'}));
    }
  }

  Future<void> _reLogin() async {
    final relogin = widget.source.account?.reLogin;
    if (relogin == null) return;
    if (_operations!.isBusy(widget.source.key)) return;
    try {
      await _operations!.execute<void>(widget.source.key, () async {
        final res = await relogin();
        if (res.error) {
          throw StateError(res.errorMessageWithoutNull);
        }
        if (res.dataOrNull != true) throw StateError('登录未完成，请重试'.tl);
      }, operation: 'relogin');
      ComicSource.notifyAvailabilityChanged(widget.source.key);
      unawaited(
          ExploreSnapshotStore.instance.clearForSource(widget.source.key));
      await ComicSourceCheckIn.instance.synchronize(sourceKey: widget.source.key);
      if (mounted) _showMessage('重新登录成功'.tl);
    } catch (error) {
      if (mounted) _showMessage('$error');
    }
  }

  /// 「登录」行的说明文字：只在使用方式与默认（账密表单）不同时才给。
  ///
  /// 返回 null 时 ListTile 不占副标题高度，内置源观感保持原样。
  ///
  /// ⚠️ 这里**不能**靠 `account.onLogin != null` 判断有没有网页登录：那个字段只有
  /// 内置源自带登录页时才挂，JS 源走的是 `openWebviewLogin`（要等能力解析出来）。
  ///
  /// 先看静态字段（安装期登记过的源有值，准确）；静态字段没给出信息时，JS 源要
  /// 现探才知道登录方式，此刻说不出准确话，宁可不给副标题——说错了比不说更糟。
  String? _loginHint(ComicSource source) {
    final account = source.account;
    if (account == null) return null;
    final webview = (account.webviewLoginUrl ?? '').isNotEmpty;
    if (webview && !account.supportsPasswordLogin) return '需要网页登录'.tl;
    if (webview) return '也可用网页登录'.tl;
    // 到这里静态字段没给出信息：JS 源（有解析器）要现探，内置源则确实只有账密。
    if (account.resolveAccountCapability != null) return null;
    if (!account.supportsPasswordLogin) {
      return '该源不支持账号密码登录'.tl;
    }
    return null;
  }

  /// 展开 / 折叠相关动画的时长。
  ///
  /// 系统开启「减少动态效果」时返回 [Duration.zero]：直接跳终态，不做尺寸过渡。
  Duration _expandDuration(BuildContext context) =>
      (MediaQuery.maybeDisableAnimationsOf(context) ?? false)
          ? Duration.zero
          : _kBuiltInExpandDuration;

  @override
  Widget build(BuildContext context) {
    final source = widget.source;
    // 登录态只在真正落定时刷新记忆值：忙碌过渡帧沿用上一帧，避免行内容在
    // 「登录行 / 资料区」之间来回切换造成的闪烁。见 [_lastLoggedIn]。
    final liveLoggedIn = _accountLoggedIn(source);
    // 依赖 Scope：协调器的忙碌状态变化会重建该分组。
    final busy = _operations?.isBusy(source.key) ?? false;
    if (!busy) _lastLoggedIn = liveLoggedIn;
    final loggedIn = busy ? _lastLoggedIn : liveLoggedIn;
    final error = _operations?.errorOf(source.key);
    final retryLogout =
        error != null && _operations?.failedOperationOf(source.key) == 'logout';
    return Column(
      key: AccountsPageKeys.row(source.key),
      // ⚠️ 必须是 `min`：列表行给的是**松约束**（列表要自己量出这一行多高），
      // `MainAxisSize.max`（默认）会让 Column 吃掉整段可用高度。无界高度下
      // `Column` 也只允许 `min`——这不是风格选择。
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildTitleRow(
          context,
          source: source,
          loggedIn: loggedIn,
          busy: busy,
        ),
        // 正文区：折叠态**不构建**正文（不是留一段 72dp 的空壳），展开态按内容
        // 自然撑开。旧实现把正文钉死 72dp、内容在区内滚，用户因此抱怨"太小了"。
        //
        // 为什么用 `AnimatedSize` 过渡而不是硬切：高度变化只发生在用户点的那一行上，
        // 该行行顶以上没有任何变化，`pixels` 不需要重设；正文高度增长时
        // `ClampingScrollPhysics` 也不会把位置 clamp 回去，所以过渡期间不会把用户
        // 的阅读位置推走。`alignment: topCenter` 让内容从标题行下沿往下展开。
        AnimatedSize(
          duration: _expandDuration(context),
          alignment: Alignment.topCenter,
          child: widget.expanded
              ? KeyedSubtree(
                  key: AccountsPageKeys.body(source.key),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        vertical: _kAccountBodyPadding),
                    child: _buildBody(
                      context,
                      source: source,
                      busy: busy,
                      error: error,
                      retryLogout: retryLogout,
                      loggedIn: loggedIn,
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
        // 分隔线固定 1dp：展开与折叠都只由它收尾，行尾永远有一条完整的线。
        const Divider(height: 1),
      ],
    );
  }

  /// 标题行：`[■] 名字 [已登录] [表|里] ▾`，**整行**都是展开 / 折叠的点击区。
  ///
  /// ## 为什么整行可点
  ///
  /// 用户原话：「点击可展开」「空白处可以展开」。标题行右侧有大量空白，把它也做成
  /// 点击区比只点箭头自然；[InkWell] 包住 40dp 的 SizedBox，水波纹覆盖整行。
  ///
  /// ## 为什么行内的表里站切换不会被连带触发展开
  ///
  /// `AnimatedSegmentedControl` 的每一档都是自己的 `GestureDetector`。Flutter 的
  /// 手势竞技场里**内层识别器先胜出**，点表站 / 里站只切站，外层 [InkWell] 收不到
  /// 这次 tap——这一点有专门的 widget 测试按住
  /// （`accounts_page_eh_site_switch_test.dart` 的「点表里站切换不会连带展开」）。
  Widget _buildTitleRow(
    BuildContext context, {
    required ComicSource source,
    required bool loggedIn,
    required bool busy,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    return Semantics(
      // 读屏能读出「已展开 / 已折叠」，与箭头表达同一件事。
      expanded: widget.expanded,
      child: InkWell(
        key: AccountsPageKeys.title(source.key),
        onTap: widget.onToggleExpanded,
        child: SizedBox(
          height: _kBuiltInRowTitleExtent,
          child: Padding(
            // 上下各 4dp：标题行主要给行内的 EH 表里站切换控件（32dp）留出
            // 完整高度，4+32+4 = 40 恰好等于 [_kBuiltInRowTitleExtent]。
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Row(
              children: [
                // 「内置源」方形图标位：它与分组标题配合，让每一行自己说明"我属于
                // 内置源组"，不必回头找标题；自定源行这里正好是空的（没有箭头、
                // 没有缩进），两类行并排时更容易一眼分开。
                const BuiltInSourceMark(),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    source.name,
                    maxLines: 1,
                    style: const TextStyle(fontSize: 20),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (loggedIn) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: colorScheme.primaryContainer,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '已登录'.tl,
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 11,
                        color: colorScheme.onPrimaryContainer,
                      ),
                    ),
                  ),
                ],
                if (loggedIn && source.key == 'ehentai') ...[
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 96,
                    child: AnimatedSegmentedControl<String>(
                      height: 32,
                      fontSize: 11,
                      segments: [
                        AnimatedSegment<String>(value: '0', label: '表站'.tl),
                        AnimatedSegment<String>(value: '1', label: '里站'.tl),
                      ],
                      selected: ehPublicSiteSelected(
                              appdata.settings.length > 20
                                  ? appdata.settings[20]
                                  : '0')
                          ? '0'
                          : '1',
                      onChanged: (busy || _opening || _savingSite)
                          ? null
                          : _changeSite,
                    ),
                  ),
                ],
                if (!loggedIn) ...[
                  const SizedBox(width: 8),
                  Text(
                    '未登录'.tl,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 12,
                      color: colorScheme.outline,
                    ),
                  ),
                ],
                const SizedBox(width: 4),
                // 展开指示：折叠时朝下（`expand_more`），展开时旋转 180° 朝上。
                //
                // 放在内容簇**末尾**（标题行右侧），且自身定宽 20：要收缩的是
                // `Flexible` 的源名，箭头在任何窄屏 / 大字号下都完整可见。
                AnimatedRotation(
                  key: AccountsPageKeys.expandIndicator(source.key),
                  turns: widget.expanded ? 0.5 : 0,
                  duration: _expandDuration(context),
                  child: Icon(
                    Icons.expand_more,
                    size: 20,
                    // 展开态用主题色、折叠态用次要色：箭头本身也能提示当前状态。
                    color: widget.expanded
                        ? colorScheme.primary
                        : colorScheme.outline,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 源分组正文：登录入口 / 资料区 / 重登 / 退出。
  ///
  /// 只被 [_AccountSourceTileState.build] 的正文区调用；这里**不管高度**——
  /// 高度由内容自然决定（`Column(min)` + `ListTile`），外层只有 `AnimatedSize`
  /// 做的尺寸过渡，没有"超出就滚动"的小窗。
  Widget _buildBody(
    BuildContext context, {
    required ComicSource source,
    required bool busy,
    required String? error,
    required bool retryLogout,
    required bool loggedIn,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (retryLogout)
          ListTile(
            title: Text('重试退出'.tl),
            // 走到这里时 `error` 必然非空（由 retryLogout 的定义保证），
            // 但类型上是可空的；给空串兜底只为满足类型，不改变显示。
            subtitle: Text(error ?? ''),
            trailing: const Icon(Icons.logout, size: _kAccountBodyIconSize),
            onTap: busy ? null : _logout,
          ),
        if (!loggedIn && !retryLogout)
          ListTile(
            title: Text('登录'.tl),
            // 登录方式说明：JS 源里有只声明网页登录的（venera 的
            // `loginWithWebview`，如 nhentai），点「登录」会直接开网页，
            // 不出现账密表单。先说清楚，用户不会以为自己点错了。
            subtitle: switch (_loginHint(source)) {
              final hint? => Text(hint),
              null => null,
            },
            onTap: busy || _opening ? null : _openLogin,
          )
        else if (loggedIn) ...[
          FutureBuilder<List<AccountInfoItem>>(
            future: _infoFuture,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                // 加载态：占位标题条 + 细进度条（见 [_AccountBodyPlaceholder]）。
                return _AccountBodyPlaceholder(
                  key: AccountsPageKeys.loading(widget.source.key),
                );
              }
              if (snapshot.hasError) {
                return ListTile(
                  leading: const Icon(Icons.error_outline,
                      size: _kAccountBodyIconSize),
                  title: Text('账号信息加载失败'.tl),
                  subtitle: Text(snapshot.error.toString()),
                  // 失败与"登录标记"是两种状态：这里只让用户重试读取，
                  // 不自动把他退出登录，也不把缓存错误当新资料。
                  trailing: TextButton(
                    onPressed: busy ? null : _requestInfo,
                    child: Text('重试'.tl),
                  ),
                );
              }
              final items = snapshot.data ?? const <AccountInfoItem>[];
              if (items.isEmpty) {
                // 无资料可显示时不渲染噪声行（例如 NH 没有资料项）。
                return const SizedBox.shrink();
              }
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final item in items)
                    if (item.builder != null)
                      item.builder!(context)
                    else
                      ListTile(
                        dense: true,
                        title: Text(item.title.tl),
                        subtitle: item.value.isEmpty ? null : Text(item.value),
                      ),
                ],
              );
            },
          ),
          // 只有源显式允许且确实提供 handler 时才显示重登；
          // EH/NH 的 reLogin 不是"重新登录"语义，不在此暴露。
          // 忙碌状态取自协调器：真实 Future 结束前同一个源只允许一份操作。
          if ((source.account?.allowReLogin ?? true) &&
              source.account?.reLogin != null)
            ListTile(
              title: Text('重新登录'.tl),
              subtitle: Text('如果登录失效点击此处'.tl),
              trailing: busy
                  ? const SizedBox.square(
                      dimension: 24,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.refresh, size: _kAccountBodyIconSize),
              onTap: busy ? null : _reLogin,
            ),
          if (!retryLogout)
            ListTile(
              title: Text('退出登录'.tl),
              trailing: busy
                  ? const SizedBox.square(
                      dimension: 24,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.logout, size: _kAccountBodyIconSize),
              onTap: busy ? null : _logout,
            ),
        ],
      ],
    );
  }
}

/// 「内置源」的方形图标位（22dp）：空心圆角方块 + 一个「内」字。
///
/// ## 为什么需要一个图标位
///
/// 分组标题是浅色小字，源行是 20sp 粗体名字。两者之间需要**第三种**形态来承担
/// "这条属于内置源组"的归属信息，否则用户往下滚十几行之后还得回头找标题。
///
/// 圆形会被误读成头像 / 状态点；方块与自定源行的「版本徽章」同属"标签"语族，
/// 但更方、更矮、只有边框没有底色，不会和徽章混淆。
///
/// ⚠️ 纯装饰：归属语义已由分组标题提供，这里 `ExcludeSemantics`，不额外朗读。
class BuiltInSourceMark extends StatelessWidget {
  const BuiltInSourceMark({super.key});

  /// 方形边长（dp）。
  static const double side = 22;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ExcludeSemantics(
      child: Container(
        width: side,
        height: side,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          border: Border.all(color: colorScheme.outlineVariant),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          '内',
          style: TextStyle(
            fontSize: 12,
            height: 1,
            fontWeight: FontWeight.w600,
            color: colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

/// 资料加载中的占位：**一条占位标题 + 细进度条**，尺寸对齐一条 `dense` 资料行。
///
/// ## 历史与现状
///
/// 旧实现（92 号计划之前）的加载态是 `Padding(16) + LinearProgressIndicator()`
/// （约 4dp 高），加载完成后换成一条甚至多条资料行（每条约 48dp）——同一个源在
/// 加载完成那一刻让列表内容整体变高，用户滑过的位置被重新夹回，表现为「往上滑又
/// 弹回原位」。当时靠"整行固定高度 + 占位与资料行同尺"压住版面跳动。
///
/// 2026-12-14 起内置源行默认**折叠**（展开态正文才渲染），折叠态根本不构建正文，
/// 资料异步到达不可能改变行高；展开态正文自然高度、由 `AnimatedSize` 过渡。
/// 本占位现在只负责一件事：**展开态下「加载中 → 已加载」的视觉过渡不塌陷成空白**。
class _AccountBodyPlaceholder extends StatelessWidget {
  const _AccountBodyPlaceholder({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: 16,
        vertical: _kAccountBodyPadding,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 96,
            height: 12,
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          const SizedBox(height: 4),
          // 细进度条：2dp，只占一条线。用定值（非不确定动画）避免测试里
          // 常驻帧循环；这一行的「正在加载」语义由列表外层与占位条共同表达。
          ClipRRect(
            borderRadius: BorderRadius.circular(1),
            child: const LinearProgressIndicator(minHeight: 2),
          ),
        ],
      ),
    );
  }
}

/// **自定源**在账号页的一块：完整套用「设置 → 漫画源」页的自定源样式。
///
/// ## 用户要求（2026-12-10，原话）
///
/// > 「在账号管理页面，要加上明确的内置与 js 源的分隔线，并且 js 源直接换为
/// >   设置-漫画源 页 的全部样式在这账号页面显示。」
///
/// 所以这一块不是"账号页自己的简化版"，而是**同一套组件**拼出来的：
///
/// ```text
/// [名字] [版本徽章]                    [开关]  [✎][↻][🗑]   ← 与漫画源页同一份布局
/// [登录 >]                                              ← 与漫画源页同一方法
/// [简繁切换      ▾]                                     ← SourceSettingsList
/// [主域名        …]
/// [图片资源站域名 ▾]
/// [图片质量      ▾]
/// ─────────────────────────────────────────────────  ← 与漫画源页一致的分隔线
/// ```
///
/// 与漫画源页的唯一差别是那个圆形开关由本块提供（用
/// [SourceEntryCompactHeaderRow.switchBuilder] 填进标题行的开关位），位置与尺寸
/// 逐像素相同。三个按钮的**动作**与漫画源页共用一份实现（[SourceActions]）。
///
/// ## 内容全部**直接展开**（不折叠、不滚小窗）
///
/// - 不折叠：漫画源页的自定源本来就恒展开（「干脆全展开吧……展开的图标就不用显示了」），
///   账号页要"全部样式"，自然也不折；
/// - 不滚小窗：上一版为了让行高恒定，把自定源内容压进一个 69dp 的
///   `SingleChildScrollView`——设置项一多就只能看到一行，用户要的"设置项直接展开"
///   根本做不到。现在这一块按内容自然撑开，防弹回改由页面级的行锚定负责
///   （见 `_AccountsPageState.didChangeScrollMetrics`）。
class _CustomSourceTile extends StatefulWidget {
  const _CustomSourceTile({
    super.key,
    required this.source,
    required this.actions,
    required this.onChanged,
  });

  final ComicSource source;

  /// 编辑 / 更新 / 删除 / 启用 / 登录行的实现（与漫画源页共用）。
  final SourceActions actions;

  /// 本块内部状态变化（如登录态翻转、开关落盘）需要页面重画时的回调。
  final VoidCallback onChanged;

  @override
  State<_CustomSourceTile> createState() => _CustomSourceTileState();
}

class _CustomSourceTileState extends State<_CustomSourceTile> {
  /// 正在保存启用状态：挡住连点。
  ///
  /// 与漫画源页的全局 `_busy` 同一语义，但粒度更细——账号页里一屏可能同时有
  /// 三四个自定源，用户连着点两个开关不该被彼此的忙碌互相阻塞。
  bool _togglePending = false;

  ComicSource get _source => widget.source;

  Future<void> _toggleEnabled(bool enabled) async {
    if (_togglePending) return;
    setState(() => _togglePending = true);
    try {
      await widget.actions.setSourceEnabled(context, _source, enabled);
    } finally {
      if (mounted) setState(() => _togglePending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final source = _source;
    return Column(
      key: AccountsPageKeys.block(source.key),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SourceEntryCompactHeaderRow(
          source: source,
          version: sourceVersionOf(source, builtInVersion: packageVersion),
          enabled: source.isEnabled,
          // 自定源恒展开、没有展开箭头（与漫画源页同一条判据）。
          collapsible: false,
          expanded: true,
          busy: _togglePending,
          onToggleExpanded: () {},
          actions: SourceEntryActions(
            // 开关不经过这里（行内开关由 switchBuilder 提供），留空即可。
            onToggleEnabled: null,
            onEdit: () => widget.actions.editSource(context, source),
            onUpdate: () => widget.actions.updateSource(context, source),
            onDelete: () => widget.actions.removeSource(context, source),
          ),
          // 行内开关：与漫画源页同一个组件、同一尺寸档；勾选值与回调住在本 State。
          switchBuilder: (context) => CircularIotToggle(
            value: source.isEnabled,
            size: CircularIotToggleSize.compactSmall,
            onChanged: _togglePending ? null : _toggleEnabled,
          ),
        ),
        // 「登录 >」一行：与漫画源页同一个方法画。
        widget.actions.loginTile(
          context,
          source,
          onChanged: () {
            // 登录态可能变了：本块重画一次（副标题要换成「已登录：xxx」）。
            if (mounted) setState(() {});
            widget.onChanged();
          },
        ),
        // 源自己声明的设置项（select / switch / input / callback），直接展开。
        ..._settings(context),
        // 与漫画源页一致的块尾分隔线（那是 `_sourceBlock` 的最后一个元素）。
        const Divider(height: 1),
      ],
    );
  }

  /// 源自己声明的设置项。
  ///
  /// ## 为什么照抄漫画源页 `_nonBuiltInSettings` 的三条分流
  ///
  /// 1. 不是 JS 源 host（声明式源）→ 协议还没有 `settings`，返回空列表，
  ///    **不画**"没有设置"的假面板（那是把"协议没支持"说成"这个源没有设置"）；
  /// 2. JS 源索引还没装载 → 如实说明"暂不可用"，同样不显示"没有设置"；
  /// 3. 其余交给 [SourceSettingsList]：源没声明设置时**什么都不画**（不传
  ///    `emptyHint`，与漫画源页同一口径）。
  ///
  /// ⚠️ 性能前提：这里只读内存（`JsSources.index` + 内存数据表），不建引擎。
  /// 账号页一次只建视口附近的几行，成本与漫画源页同量级。
  List<Widget> _settings(BuildContext context) {
    final host = nonBuiltInSettingsHostFor(_source);
    if (host is! JsSourceSettingsHost) return const [];
    if (!host.isAvailable) {
      // 与漫画源页共用同一句准确说明（"为什么没有设置项"不该由两个页面各写一份）。
      return [
        ListTile(
          title: const Text('设置项暂不可用'),
          subtitle: Text(host.unavailableDescription ??
              '该源的安装信息还没有就绪，请重新安装该源后再试'),
        ),
      ];
    }
    return [
      SourceSettingsList(
        // Key 带上源 key：同一列表里有几十个源的设置面板，没有 Key 时 Flutter 会按
        // 位置复用 State，切换源后会残留上一项的值。
        key: ValueKey<String>('custom-source-settings-${_source.key}'),
        host: host,
        // 不传 emptyHint：见上方 [SourceSettingsList] 与 [ComicSourcesSettings]
        // 的同一口径——源没声明设置时什么都不画。
        onSaveError: (error) =>
            widget.actions.showMessageForPage('设置保存失败：$error'),
      ),
    ];
  }
}
