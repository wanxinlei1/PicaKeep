import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter_reorderable_grid_view/widgets/reorderable_builder.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/local_favorites_sort_sheet.dart';
import 'package:picakeep/components/local_favorite_update_dialog.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/components/layout.dart';
import 'package:picakeep/components/library_view_selector.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/app_runtime_mode.dart';
import 'package:picakeep/foundation/download.dart';
import 'package:picakeep/foundation/local_favorite_group_models.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart'
    show LocalFavoriteOperationToken;
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorites_auto_update.dart';
import 'package:picakeep/foundation/local_favorites_sort.dart';
import 'package:picakeep/foundation/local_favorites_update.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/foundation/service_data_source.dart';
import 'package:picakeep/tools/translations.dart';

import '../../components/scrollable.dart';
import '../local_search_page.dart';
import 'favorite_group_actions.dart';
import 'favorite_group_bridge.dart';
import 'favorite_group_folder_tile.dart';
import 'favorite_group_pager.dart';
import 'favorite_group_tab_strip.dart';
import 'local_folder_copy_sheet.dart';
import 'local_favorites.dart';
import 'network_favorites_page.dart';
import 'network_sources_reorder_list.dart';
import 'network_sources_toggle_fab.dart';

const _kSecondaryTopBarHeight = 48.0;
const _kDrawerAnimationDuration = Duration(milliseconds: 220);

/// 抽屉滚动流最顶上的留白（第一个 `SliverToBoxAdapter`）。
const _kFoldersDrawerTopGap = 8.0;

/// 「网络」标题行的**固定**高度。
///
/// 为什么必须是固定值而不是让 `Text` 自然撑开：展开态要把网络区撑到
/// 「抽屉可用高度 − 下方各段之和」，那个减法需要每一段高度可预测。
/// 若这里随字号缩放变高，网络区就会多占，把分组 chip 行挤出视口
/// （用户就点不到分组了）。
const _kNetworkSourcesHeaderHeight = 24.0;

/// 网络区下沿的 `Divider`（1）+ 其后留白（8）。
const _kNetworkSourcesDividerAndGap = 9.0;

/// 展开态网络区必须为下方这几段预留的高度。
///
/// 顺序与 `_buildFoldersDrawer` 的 sliver 序列一致：
/// `顶部留白 → 标题 → [网络区] → Divider+留白 → 操作区 → 分组 chip 行`
/// （收藏夹网格在 chip 行之后，会被推到视口外 —— 用户要的"不给滚到下面去"）。
const _kNetworkSourcesExpandedReserved = _kFoldersDrawerTopGap +
    _kNetworkSourcesHeaderHeight +
    _kNetworkSourcesDividerAndGap +
    FavoritesActionRow.itemHeight +
    FavoriteGroupTabStrip.tabHeight;

/// 抽屉流里"组数据还没到"那一块的占位高度：够放一个转圈，又不至于把
/// 上方的网络源区与操作区顶出屏幕。
const _kGroupFlowLoadingHeight = 120.0;

/// 抽屉流里空分组空态的**最小**高度。
///
/// `FavoriteGroupEmptyState` 内部是 `Center` + `SingleChildScrollView`，本身没有
/// 固有高度；放进 `SliverToBoxAdapter` 必须给一个定值，否则高度无界。
///
/// 实测高度（`_groupEmptyStateHeight`）的真实价值**不是**"消除 RenderFlex"——
/// 空态内层的 `SingleChildScrollView` 本来就能自己滚，不会抛 overflow；
/// 价值在于**别让那层内层 SCSV 抢走外层的拖拽**（嵌套滚动陷阱：手指落在空态
/// 区域时先被内层消费，外层整页滚不动）。给足高度后内层没有可滚范围，手势
/// 直接透到外层。212 vs 200 那 12 dp 的差别不必强调，这里作为下限保留。
const _kGroupFlowEmptyMinHeight = 200.0;

/// 空态内容的固定垂直间隙（图标↔标题 12 + 标题↔副标题 4 + 副标题↔按钮 16）。
const _kGroupEmptyStateGaps = 12.0 + 4.0 + 16.0;

/// 空态里按钮行的最小高度（`FilledButton` 的 40 dp 视觉高度 + Wrap 余量）。
const _kGroupEmptyStateButtonRow = 44.0;

/// pager 多选栏的**最小**高度（1 倍字号下"标题 + 动作"同行的实际栏高）。
///
/// 不能当定值用：2 倍字号下 `_buildSelectionBar` 的两层 `Wrap` 会换行，栏变高，
/// 而外层只能从网格高度里让出差额——网格不可滚，被裁的夹就救不回来了。
/// 真实高度由 `_groupSelectionBarHeight` 按当帧宽度/字号实测后取 max。
const _kGroupSelectionBarHeight = 56.0;

enum FavoritesView { local, remote }

/// 长按分组页签弹出的**组菜单**里的动作。
///
/// 菜单是"针对某一组"的（用户原话「还能具体到某个菜单」），所以每一项都作用于
/// 被长按的那一组，而不是"当前选中的组"。
enum _GroupManageAction {
  rename,
  reorderFolders,
  reorderGroups,
  createGroup,
  delete,
}

String _favoritesViewLabel(FavoritesView view) {
  switch (view) {
    case FavoritesView.local:
      return '本地';
    case FavoritesView.remote:
      return '远程';
  }
}

/// 档位图标（36 号）：与图集页 / 已下载页 / 图片收藏页**逐字相同**的视觉语言。
IconData _favoritesViewIcon(FavoritesView view) {
  switch (view) {
    case FavoritesView.local:
      return Icons.folder_outlined;
    case FavoritesView.remote:
      return Icons.cloud_outlined;
  }
}

FavoritesView _favoritesViewFromSetting(String value) {
  return normalizeTwoWayLibraryView(value) == 'remote'
      ? FavoritesView.remote
      : FavoritesView.local;
}

String _favoritesViewToSetting(FavoritesView view) {
  return view == FavoritesView.remote ? 'remote' : 'local';
}

/// 批量「更新卡片信息」的结果汇总口径（多夹流程用）。
///
/// 单夹更新继续用 [buildLocalFavoriteUpdateSummary]（文案逐字不变）；这里只服务
/// [_MainFavoritesPageState._updateCardInfoForFolders] 一次选多个夹的流程。
///
/// 为什么按**夹**分类而不是把条数直接相加：用户选的是收藏夹，提示要先回答
/// "哪几个夹成了、哪几个没成"，再补总条数，否则"已更新 12 条"看不出是一个夹
/// 成功还是三个夹各 4 条。
///
/// - **成功** = 该夹至少写回 1 条且没有失败条目；
/// - **失败** = 该夹有条目失败（哪怕同时也有成功的 —— 这个夹没弄干净）；
/// - **没有可更新的条目** = 空夹 / 来源全不支持 / 用户在进度框里点了取消；
/// - [unprocessedFolders] = 用户取消后**根本没跑**的夹数，单独说明，不算进失败。
@visibleForTesting
String buildLocalFolderBatchUpdateSummary(
  List<LocalFavoriteUpdateReport> reports, {
  int unprocessedFolders = 0,
}) {
  var succeededFolders = 0;
  var failedFolders = 0;
  var idleFolders = 0;
  var updatedComics = 0;
  var cancelled = false;
  String? firstError;
  for (final report in reports) {
    updatedComics += report.updated;
    firstError ??= report.firstErrorMessage;
    if (report.cancelled) cancelled = true;
    if (report.failed > 0) {
      failedFolders++;
    } else if (report.updated > 0) {
      succeededFolders++;
    } else {
      idleFolders++;
    }
  }
  if (succeededFolders == 0 && failedFolders == 0) {
    if (cancelled || unprocessedFolders > 0) {
      final parts = <String>['已取消更新'];
      if (idleFolders > 0) parts.add('$idleFolders 个没有可更新的条目');
      if (unprocessedFolders > 0) parts.add('$unprocessedFolders 个未处理');
      return parts.join('，');
    }
    return '没有需要更新的条目';
  }
  final parts = <String>['成功 $succeededFolders 个（共更新 $updatedComics 条）'];
  if (failedFolders > 0) parts.add('失败 $failedFolders 个');
  if (idleFolders > 0) parts.add('$idleFolders 个没有可更新的条目');
  if (cancelled) parts.add('已取消');
  if (unprocessedFolders > 0) parts.add('$unprocessedFolders 个未处理');
  final summary = parts.join('，');
  return firstError == null ? summary : '$summary。原因示例：$firstError';
}

class _FavoritesPageSession {
  static String? currentFolder;

  /// 当前选中的**组 ID**（权威身份，不是下标，也不是组名）。
  static String? currentGroupId;
  static bool foldersExpanded = true;

  /// 网络源区此刻是否展开（仅本地视图有意义）。
  ///
  /// 与 `currentFolder` 一样是**跨页面实例**保留的内存态：主 tab 虽然保活，
  /// 但页面被重建（如路由整页刷新）时仍要停在用户离开前那一态，不能悄悄
  /// 变回默认折叠。只在**用户自己**切换展开/折叠或进源/收起时更新；
  /// **不持久化磁盘**，重启应用回到默认折叠。
  static bool networkSourcesExpanded = false;
}

class MainFavoritesPage extends StatefulWidget {
  const MainFavoritesPage({super.key});

  /// 顶栏放大镜在收藏页内要收窄到的**当前收藏夹**（124 §124.10 F2）。
  ///
  /// 由 [_MainFavoritesPageState.build] 每次同步（= `_currentFolder`，远程视图
  /// 为 null）、`dispose` 时清 null；只读，供 `main_page.dart` 的顶栏搜索按钮
  /// 读取：当前主 tab 是收藏页且这里非空 → 只搜该夹；否则保持全局搜索。
  ///
  /// 为什么不直接用 `_FavoritesPageSession.currentFolder`：那是"上次停留"的
  /// 会话记忆（切 tab 保留、State 重建还原），并不代表"用户此刻在收藏页内"；
  /// 顶栏搜索是否收窄由 `main_page.dart` 按当前 tab 再判一次
  /// （`favoritesTopBarSearchFolder`）。
  static String? get currentSearchFolder => _currentSearchFolder;

  static String? _currentSearchFolder;

  /// 仅供测试：清空跨页面实例保留的会话状态（夹 / 组 / 开合）。
  ///
  /// 生产代码不调用。页面在 `initState` 里从 `_FavoritesPageSession` 还原是
  /// **刻意**的"切到别的 tab 再回来仍在原夹"行为，别为此改还原逻辑；
  /// 测试需要每条用例都从确定的根状态开始，所以给一个显式重置入口。
  ///
  /// 不重置的后果（167 实测）：上一条用例停在夹内 ⇒ `currentFolder` 残留 ⇒
  /// 新页面挂载即还原成"在夹里" ⇒ `_drawerVisible == false` ⇒ 抽屉被
  /// `AnimatedSlide` 平移出视口（整条 -100% 高）。此时内容区 `maxScrollExtent`
  /// 为 0，`ensureVisible` **没有位移可做**，分组 chip 永远救不回视口。
  @visibleForTesting
  static void debugResetSession() {
    _FavoritesPageSession.currentFolder = null;
    _FavoritesPageSession.currentGroupId = null;
    _FavoritesPageSession.foldersExpanded = true;
    _FavoritesPageSession.networkSourcesExpanded = false;
    _currentSearchFolder = null;
  }

  /// 网络源排序的**保存入口**，仅供测试替换。
  ///
  /// 生产为 null ⇒ 走 [ComicSourcePreferences.saveConfig]（唯一写入口）。
  /// 测试环境没有 `path_provider` 插件，`saveConfig` 必抛
  /// `MissingPluginException`；但要验的正是"拖动 → 把新顺序交给保存入口"这条
  /// 接线，所以给一个记录用的替身，**不改变生产路径的任何行为**。
  @visibleForTesting
  static Future<void> Function(ComicSourceSettings config)?
      debugNetworkSourceOrderSaver;

  /// 收起态「只显示 3 行」的口径，仅供测试直接验算。
  ///
  /// 生产里这几个算法都由 [_NetworkSourcesSection] 私有持有（页面级私有的
  /// 嵌套类，测试拿不到）；而"高度与 `itemCount` 同口径"恰恰是最需要被单独
  /// 钉住的契约——它一旦漂移，表现是最后一行被裁一半（只在某些屏宽才出现，
  /// 靠整页 UI 用例很难覆盖到所有宽度）。所以在这里开一个只读窗口，
  /// **不改变生产路径的任何行为**。
  @visibleForTesting
  static ({
    int Function(double sectionWidth) columns,
    int Function(double sectionWidth, int sourceCount) rows,
    int Function(double sectionWidth, int sourceCount) visibleCount,
  }) get debugNetworkSourcesCollapsedLayout => (
        columns: _NetworkSourcesSection.collapsedColumns,
        rows: _NetworkSourcesSection.collapsedRows,
        visibleCount: _NetworkSourcesSection.collapsedVisibleCount,
      );

  /// 收起态「只显示几行」的上限，仅供测试断言。
  @visibleForTesting
  static int get debugNetworkSourcesCollapsedMaxRows =>
      _NetworkSourcesSection.kCollapsedMaxRows;

  /// 自动更新信息的 runner 替身，仅供测试替换（124 §124.2）。
  ///
  /// 生产为 null ⇒ 走真实「更新卡片信息」链路（一次 `fetchOnlineComicDetail`
  /// 拿全 name/author/tags/coverPath）。测试环境（`FLUTTER_TEST`）下若仍为 null，
  /// 自动更新**整体关闭** —— 既有 widget 测试会 pump 本页并进入夹，不关闭就会
  /// 真的发网络请求；要验证自动更新时显式注入记录用 runner 即可。
  @visibleForTesting
  static LocalFavoriteAutoUpdateRunner? debugAutoUpdateRunner;

  @override
  State<MainFavoritesPage> createState() => _MainFavoritesPageState();
}

class _MainFavoritesPageState extends State<MainFavoritesPage> with SingleTickerProviderStateMixin {
  final _favoritesManager = LocalFavoritesManager();
  final _selectedComics = <FavoriteItem>[];
  final _foldersScrollController = ScrollController();
  final _viewSelectorKey = GlobalKey();
  final RemoteLibraryClient? _remoteClient =
      RemoteLibraryClient.tryFromCurrentSettings();

  StreamSubscription<List<FavGroup>>? _foldersSubscription;
  StreamSubscription<FavoriteGroupUiSnapshot>? _groupsSubscription;

  bool _loading = true;

  /// 抽屉开合，**只承载远程视图语义**。
  ///
  /// 本地视图的可见性由 `_drawerVisible` 决定（本地恒展开），本字段在本地
  /// 近似"只写不读"——它仍被写入/还原，只是不参与本地可见性判断。
  /// **别用它判断本地是否可见**，也别说"`false` 就是收起了"。
  bool _foldersExpanded = true;
  String? _currentFolder;
  ComicSource? _selectedNetworkSource;
  List<String> _folders = [];
  final Map<String, int> _folderCounts = {};
  final Map<String, List<RemoteFavoriteItem>> _remoteFolderItems = {};
  int _contentVersion = 0;
  FavoritesView _view = _favoritesViewFromSetting(
    appdata.settings[favoritesLibraryViewSettingIndex],
  );
  String? _loadIssue;
  DateTime? _lastManualRemoteRefreshAt;

  /// 夹内列表的全局排序偏好（124 §124.1）。
  ///
  /// 为什么全局不按夹：用户定「排序是通用显示方式，不记某个夹」——换夹不该
  /// 重新选。初始「默认」，initState 从 prefs 读回；只影响展示顺序，不写库、
  /// 不改 `display_order`。
  LocalFavoritesSort _favoritesSort = LocalFavoritesSort.defaultOrder;

  /// 自动更新信息的后台**串行**队列（124 §124.2）：封面解析不到/点到的条目丢进来，
  /// 队列内部判开关、是否需要、去重、冷却；一次只跑一条，静默不提示。
  late final LocalFavoritesAutoUpdateQueue _autoUpdateQueue =
      _createAutoUpdateQueue();

  /// 滚停后多久恢复自动更新 / 刷新列表（124 §124.10 F1）。
  ///
  /// 防抖 ~300ms：用户连续 fling 时 `ScrollEnd` 与下一次 `ScrollStart` 之间
  /// 可能只隔几十毫秒；等一小段确认真的停稳再 resume + 刷新，避免刚恢复又被
  /// 下一次滚动打断、或滚动中刷新列表。
  static const Duration _autoUpdateScrollResumeDelay =
      Duration(milliseconds: 300);

  /// 夹内漫画列表此刻是否处于滚动中（124 §124.10 F1）。
  ///
  /// `ScrollStartNotification` 置 true；`ScrollEndNotification` 后经
  /// [_autoUpdateScrollResumeDelay] 防抖才置 false（期间又来 ScrollStart 会取消
  /// 计时）。滚动期间：队列暂停开始下一条；成功的自动更新只挂
  /// [_pendingAutoUpdateRefresh]，等滚停再 `_contentVersion++`，避免滚动中重建
  /// 列表「卡手」。
  bool _comicsScrolling = false;

  /// 滚停恢复计时的防抖 Timer（见 [_autoUpdateScrollResumeDelay]）。
  Timer? _autoUpdateScrollResumeTimer;

  /// 滚动期间有自动更新成功、但还没刷新列表（等滚停后统一刷）。
  bool _pendingAutoUpdateRefresh = false;

  // ── 分组（本地视图）──────────────────────────────────────────────────────
  //
  // `_groupsSnapshot` 只由数据层已提交快照赋值：切组**不重读**，也不 init 两库。
  // 结构操作（增改排删/移动/复制）失败时不改写快照，界面停在旧状态并提示原因。
  FavoriteGroupUiSnapshot? _groupsSnapshot;
  String? _selectedGroupId;
  String? _groupIssue;
  bool _groupLoading = false;
  bool _groupRecoveryRetrying = false;
  String? _groupRecoveryIssue;
  bool _groupStructureBusy = false;

  /// 打开中的夹是否属于当前组以外（从搜索结果直接进夹时会出现）。
  String? _currentFolderGroupId;

  /// 抽屉流里的分组段此刻是否处于多选态（只用于外层高度：多选栏 +56）。
  ///
  /// 权威状态在 `FavoriteGroupPager` 内部；这里只是它的一个镜像，
  /// 由 `onEnterSelectionChanged` 回填，**不**参与任何选中判定。
  bool _groupFlowSelecting = false;

  /// 指挥 pager 退出多选的通道（系统返回键在收藏页拦下"退多选"这一层时用）。
  ///
  /// 用控制器而不是"页面自己把 `_groupFlowSelecting` 置 false"：多选的真实
  /// 状态在 pager 的私有字段里，页面单方面改标志会让多选栏/夹高亮还留着，
  /// 与高度算式不一致。见 `PagerSelectionController` 的注释。
  final PagerSelectionController _groupSelection = PagerSelectionController();

  /// 指挥**夹内漫画多选**退出的通道（与上面那条并列，各管一层）。
  ///
  /// 夹内多选状态在 `ComicsPageView._selecting` 里，收藏页拿不到；返回键先被
  /// 本页 `PopScope` 接走，所以必须由这里下发"退回不选"。见
  /// `ComicsSelectionController` 的注释。
  final ComicsSelectionController _comicSelection = ComicsSelectionController();

  /// 量"分组段顶部在屏幕上的 y"用的锚点（见 [_availableFlowHeight]）。
  final GlobalKey _groupFlowAnchorKey = GlobalKey();

  // ── 网络源区展开/折叠（81 号计划）────────────────────────────────────────

  /// 「网络」源区此刻是否**展开铺满**中间区域。
  ///
  /// 展开态（用户原话"其实是算作展开"）下：网络源区吃掉中间整段高度、自己滚，
  /// 把操作区 / 分组 chip 行 / 夹网格推下去（见 [_buildFoldersDrawer] 的
  /// `NeverScrollableScrollPhysics` 与 `_NetworkSourcesSection` 高度）。
  ///
  /// **进源时仍收起、返回时恢复进入前状态**（81 号计划 §14）：
  /// - 进源时置 `false` 是 §4 P0 的原设计：源页内容区与展开的网络区都在同一段
  ///   高度里，展开区占满会把下面的操作区/分组栏顶掉；
  /// - 但用户是从哪一态点进去的，返回时就该回到那一态——所以进源前先用
  ///   [_networkSourcesExpandedBeforeEnter] 记下用户意图，退出源时再还原；
  /// - 展开态只在本地视图有意义：远程视图的 `_drawerVisible` 走另一套语义，
  ///   [_toggleNetworkSources] 与构建处都按 `_isRemoteView` 门控。
  bool _networkSourcesExpanded = false;

  /// 进入当前网络源**之前**网络区是展开还是折叠：退出源时据此恢复。
  ///
  /// 只在 [_openNetworkSource] 里写入——进源那一刻用户留下的状态，是返回时唯一
  /// 需要还原的用户意图。恢复时只读不清零，这样 State 重建或有别的退出路径先
  /// 跑了，仍能拿到同一答案。手动切换展开态只改 [_networkSourcesExpanded]，不
  /// 改它；下一次进源会按那一刻的真实状态覆盖。
  bool _networkSourcesExpandedBeforeEnter = false;

  // 拖动时只改变几何进度，松手才写会话，取消或反向拖回不改变状态。
  late final AnimationController _panel;

  /// 完整行程（dp）：手指滑满这么多，面板从收起走到展开。
  ///
  /// 2027-01-01 真机反馈「不跟手」后，从固定 164dp（≈ 收起态三行高，会把
  /// 374dp 的高度差放大 2.36 倍）改成 **1:1**：由 `_NetworkSourcesSection`
  /// 在布局时回填 `full − collapsed`（展开/收起的高度差全长）。手指走多少
  /// 面板边界就走多少，手和边界对得上。
  double _panelTravel = 164.0;

  // 收起态（上滑 / 顶部下拉都算）上「生效位移」到 40dp 就算跨过展开阈值；
  // DragStartBehavior.start 会先吃掉设备阈值那 8~18dp。
  // 旧口径 60dp 是 down 行为下含阈值补发的总位移；改 start 后若仍取 60dp，
  // 从顶栏 / 网络标题起手时上方空间不够（距屏幕顶只剩 ~24–80dp），所以按
  // 生效位移重标定为 40dp（8dp 设备约手指 48dp，默认 18dp 阈值约 58dp）。
  static const _openDistance = 40.0;

  /// 松手弹性收尾的过冲上限（占全程的比例）。`easeOutBack` 会越过目标再回落，
  /// `_panel` 的 bounds 必须放宽 ±6% 才吃得到；拖动跟手期间仍 clamp 回 0..1。
  /// 6% × 全程（约 366dp）≈ 22dp，`_NetworkSourcesSection` 外层有 ClipRect，
  /// 不会溢到屏幕上。
  static const _panelOvershoot = 0.06;
  double? _dragOrigin;

  /// 本次拖动把手指位移换算成进度轴的符号（见 [_panelAxis]）。
  double _panelAxisSign = -1;

  /// 本次拖动按下点的全局 y：[_startPanelDrag] 据此判起手方向（上滑 / 下拉）。
  double _panelDownY = 0;

  void _alignDrawer() {
    if (_foldersScrollController.hasClients) {
      final position = _foldersScrollController.position;
      if (position.hasPixels && position.pixels != position.minScrollExtent) {
        position.jumpTo(position.minScrollExtent);
      }
    }
  }

  void _setNetworkSourcesExpanded(
    bool expanded, {
    int milliseconds = 320,
    Curve curve = Curves.easeOutCubic,
  }) {
    _dragOrigin = null;
    _networkSourcesExpanded = expanded;
    _FavoritesPageSession.networkSourcesExpanded = expanded;
    if (expanded && !_isRemoteView) _alignDrawer();
    _panel.animateTo(
      expanded ? 1 : 0,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : Duration(milliseconds: milliseconds),
      curve: curve,
    );
  }

  /// 进度轴：值 =（轴坐标 − 起手原点）/ 行程。
  ///
  /// 展开态（上滑收起）与收起态下拉都是手指往下（dy 增大）进度增大；
  /// 收起态上滑是手指往上（dy 减小）进度增大，取负。起手方向在
  /// [_startPanelDrag] 里按 down → accept 的位移确定，拖动全程不变。
  /// 拖动结束才切换开合状态，反向拖回及松手甩速始终沿用起手时的方向。
  double _panelAxis(double dy) => _panelAxisSign * dy;

  void _handlePanelDragDown(DragDownDetails details) {
    _panelDownY = details.globalPosition.dy;
  }

  /// 收起态下拉只有外层收藏夹列表在顶部时才算「展开」；滚到中间时下拉仍归
  /// 外层滚动，网络区不抢手势（见 [_PanelDrag.hasSufficientGlobalDistanceToAccept]）。
  bool _canPullDownFromTop() {
    if (!_foldersScrollController.hasClients) return true;
    final position = _foldersScrollController.position;
    return position.pixels <= position.minScrollExtent + 0.5;
  }

  void _startPanelDrag(DragStartDetails details) {
    _alignDrawer();
    _panel.stop();
    // DragStartBehavior.start：onStart 的 globalPosition 是 accept 时刻的位置。
    // 收起态下拉（手指往下）与展开态上滑（轴取负）都是进度增大的方向。
    final pulledDown = details.globalPosition.dy > _panelDownY;
    _panelAxisSign = _networkSourcesExpanded || pulledDown ? 1 : -1;
    setState(() {
      _dragOrigin =
          _panelAxis(details.globalPosition.dy) - _panel.value * _panelTravel;
    });
  }

  void _updatePanelDrag(DragUpdateDetails details) {
    final origin = _dragOrigin;
    if (origin == null) return;
    final next = (_panelAxis(details.globalPosition.dy) - origin) / _panelTravel;
    // 过冲只留给松手后的弹性收尾；跟手期间进度不越过 0..1。
    _panel.value = next.clamp(0.0, 1.0);
  }

  void _finishPanelDrag([DragEndDetails? details]) {
    if (_dragOrigin == null) return;
    final velocity = _panelAxis(details?.primaryVelocity ?? 0);
    final fraction = _panel.value;
    final threshold = _networkSourcesExpanded
        ? 0.5
        // 1:1 后行程就是「展开 − 收起」的高度差；矮窗/小屏下它可能短于
        // 40dp，`_openDistance / _panelTravel` 会 >1（`fraction >= threshold`
        // 永远不成立，只能靠甩速）。封顶 1.0：拖满仍算展开。
        : math.min(_openDistance / _panelTravel, 1.0);
    final target = details == null
        ? _networkSourcesExpanded
        : fraction == 0 || fraction == 1 || velocity.abs() < 700
            ? fraction >= threshold
            : velocity > 0;
    // 松手后的收尾（吸附 / 弹回 / 甩）统一 320ms / easeOutBack：末端轻微过冲
    // 再回落，不再用 160/210ms 的 easeOutCubic「赶着结束」；点击的 320ms
    // easeOutCubic 是用户认可的基准，不改。
    setState(() => _setNetworkSourcesExpanded(target,
        milliseconds: 320, curve: Curves.easeOutBack));
  }

  // 没有网络源或处于远程/内容视图时，不拦截原来的滚动与返回。
  bool get _canExpandSources => !_isRemoteView && _drawerVisible &&
      ComicSource.listedSources.any((source) => source.favoriteData != null);

  Widget _dragRegion(String name, Widget child, {bool collapse = false}) {
    final enabled = _canExpandSources && _networkSourcesExpanded == collapse;
    // RawGestureDetector 不会自动给自定义识别器传入设备阈值。与外层
    // Scrollable 使用同一设置，避免小步上滑先被整页滚动接走；也让收起态
    // 「外层在顶部时下拉展开」与外层用同一个阈值竞争。
    final settings = MediaQuery.maybeGestureSettingsOf(context);
    return RawGestureDetector(
      key: ValueKey('network-sources-$name'),
      behavior: HitTestBehavior.opaque,
      gestures: {
        if (enabled)
          _PanelDrag: GestureRecognizerFactoryWithHandlers<_PanelDrag>(
            _PanelDrag.new,
            (drag) {
              drag
                ..gestureSettings = settings
                // 顶栏可能只有这一个识别器，轻触时不要直接触发回顶。
                ..onlyAcceptDragOnThreshold = true
                // 收起态还接受「外层在顶部时向下拉」展开；展开态操作行只接上滑。
                ..allowDownward = !collapse
                ..canPullDownFromTop = _canPullDownFromTop
                ..onDown = _handlePanelDragDown
                // 保持默认的 DragStartBehavior.start：onStart 的 globalPosition
                // 是 accept 时刻的位置，且不会补发 accept 前累积的位移。若改回
                // down，accept 那一帧会把阈值前的 ~18dp 位移一次补进进度
                // （_dragOrigin 记的是按下位置）⇒ 高度一帧掉约 45dp，手指先
                // 没反应、再跳一大段——真机反馈的「不跟手」就是它。
                ..onStart = _startPanelDrag
                ..onUpdate = _updatePanelDrag
                ..onEnd = _finishPanelDrag
                ..onCancel = _finishPanelDrag;
            },
          ),
      },
      child: child,
    );
  }

  /// 每次点击同时启动双波峰闪烁与复用的排序操作提示。
  int _networkSourcesFlashToken = 0;

  /// 切换展开态（悬浮按钮）。
  void _toggleNetworkSources() {
    if (_isRemoteView) return;
    setState(() {
      _setNetworkSourcesExpanded(!_networkSourcesExpanded);
    });
  }

  /// 「排序」按钮在**展开态**的语义：让整列网络源闪几下。
  void _flashNetworkSourcesOrderHint() {
    setState(() {
      _networkSourcesFlashToken++;
    });
    showOperationFeedback(context, '长按网络源可拖动排序'.tl,
        kind: OperationFeedbackKind.hint);
  }

  /// 拖动排序松手后写回 `pageOrder['favorites']`。
  ///
  /// ## 复用既有存储，不新建
  ///
  /// 顺序 = `ComicSourceSettings.pageOrder['favorites']`（键为源的 `key`），
  /// 与「设置 → 关联页面管理 → 网络收藏」**同一份数据**：那边是
  /// `comic_sources_settings.dart` 的 `config.pageOrder[_section] = ...` +
  /// `ComicSourcePreferences.saveConfig(config)`，这里是同一对调用。所以任一侧
  /// 改完，另一侧读 `orderPages('favorites', ...)` 就看到新顺序。
  ///
  /// ## 失败要回滚界面
  ///
  /// 先在本地列表上排好序（拖动时视觉已经是新顺序），保存失败时把配置里的
  /// 旧顺序写回去——否则界面显示一个"其实没存上"的顺序，重启就跳回去。
  Future<void> _saveNetworkSourceOrder(List<String> orderedKeys) async {
    final saver =
        MainFavoritesPage.debugNetworkSourceOrderSaver ??
            _defaultNetworkSourceOrderSaver;
    final config = ComicSourceSettings.fromSettings(appdata.settings);
    final previous = List<String>.of(config.pageOrder['favorites'] ?? const []);
    config.pageOrder['favorites'] = List<String>.of(orderedKeys);
    try {
      await saver(config);
    } catch (error) {
      if (!mounted) return;
      // 只回滚**这一槽**：落盘用的是配置快照 + 协调器合并，失败时其它字段不受
      // 影响；这里把界面上那份顺序退回去，让用户看到的和盘上的一致。
      final rolledBack = ComicSourceSettings.fromSettings(appdata.settings);
      rolledBack.pageOrder['favorites'] = previous;
      try {
        await saver(rolledBack);
      } catch (_) {
        // 回滚本身也失败：盘上仍是旧顺序，界面在下一次读配置时自然对齐，
        // 这里不再叠加第二条提示（用户已经看到失败原因）。
      }
      if (!mounted) return;
      showFavoriteGroupMessage(
        context,
        '网络源排序保存失败：$error',
        status: OperationFeedbackStatus.failed,
      );
    }
  }

  /// 生产保存路径：`ComicSourcePreferences.saveConfig`（全项目唯一写入口，
  /// 与设置页「关联页面管理」同一个函数）。
  static Future<void> _defaultNetworkSourceOrderSaver(
    ComicSourceSettings config,
  ) =>
      ComicSourcePreferences.saveConfig(config);

  /// 多选栏的**真实高度**（由 `FavoriteGroupPager` 内部 `AnimatedSize` 量得，
  /// 经 `onSelectionBarHeightChanged` 上报）。
  ///
  /// 为什么不再手算：手算的 `_groupSelectionBarHeight` 按字宽/行高 + 内边距 + 余量
  /// 拼出 ~110 dp，而 `Wrap` 真实布局只有 ~52 dp ⇒ 蓝条被撑高、底部留白
  /// （227 用户反馈「怎么变的更高了」）。现在以**真实测量**为准。
  ///
  /// null = 还没上报过（首次进入多选），[contentH] 用
  /// [_kGroupSelectionBarHeight] 兜底一帧。
  double? _selectionBarHeight;

  /// pager 上报多选栏真实高度（pager 侧已去重，只在数值变化时报）。
  void _handleSelectionBarHeightChanged(double height) {
    if (!mounted || _selectionBarHeight == height) return;
    setState(() => _selectionBarHeight = height);
  }

  // 后台静默刷新进行中的计数。localDataVersion 等触发 _loadFolders(quiet: true)
  // 期间，LocalFavoritesManager.init() 会无条件经 allFoldersStream 发出旁路通知
  // （_handleFoldersChanged），该路径同样必须以 quiet 语义处理，否则本地视图浏览
  // 网络收藏（currentFolder==null）时抽屉仍会被强制展开遮盖内容。
  int _silentRefreshDepth = 0;

  bool get _isRemoteView => _view == FavoritesView.remote;

  /// 抽屉此刻是否**真的可见** —— 构建处读抽屉状态的唯一判据。
  ///
  /// 本地视图恒展开（只要没进夹、没选中网络源）：夹列表页就是整页滚动流
  /// （网络源区 → 5 个操作按钮 → 分组 chip 行 → 夹网格），没有"再点一下
  /// 才展开"的第二态。进夹与选中网络源仍收起，因为那两态的内容区是另一片
  /// 独立内容，展开的抽屉（不透明 `Material`，几何与内容区完全重合）会把
  /// 它整块盖住。
  ///
  /// 远程视图完全沿用旧语义，由 `_foldersExpanded` 原样承载。
  bool get _drawerVisible => _isRemoteView
      ? _foldersExpanded
      : (_currentFolder == null && _selectedNetworkSource == null);

  @override
  void initState() {
    super.initState();
    // 同步还原上次会话状态，使第一帧就是正确展开状态，避免从默认值动画过去
    _currentFolder = _FavoritesPageSession.currentFolder;
    _selectedGroupId = _FavoritesPageSession.currentGroupId;
    // 网络源区展开态同样跨 State 重建保留：主 tab 保活时 State 不销毁，展开态
    // 天然还在；万一页面被重建，也从会话还原，避免用户离开时是展开、回来变成
    // 折叠。会话值只由用户动作/进源收起写入，见 `_setNetworkSourcesExpanded`。
    _networkSourcesExpanded = _FavoritesPageSession.networkSourcesExpanded;
    // bounds 放宽 ±6% 让松手后的 easeOutBack 能真的过冲再回落（0..1 会把过冲
    // clamp 掉）；拖动跟手期间由 `_updatePanelDrag` clamp 回 0..1，点击的
    // easeOutCubic 也不越界。
    _panel = AnimationController(
      vsync: this,
      value: _networkSourcesExpanded ? 1 : 0,
      lowerBound: -_panelOvershoot,
      upperBound: 1 + _panelOvershoot,
    );
    // 夹列表页的初始开合直接问 `_drawerVisible`：本地恒展开、远程按
    // `_foldersExpanded`（首帧仍是它的初始值 true），与后续构建同一判据。
    _foldersExpanded = _currentFolder != null
        ? _FavoritesPageSession.foldersExpanded
        : _drawerVisible;
    _FavoritesPageSession.foldersExpanded = _foldersExpanded;
    ComicSource.availabilityChanges.addListener(_handleSourceAvailability);
    App.localDataVersion.addListener(_handleLocalDataRefresh);
    App.serviceConfigVersion.addListener(_handleLocalDataRefresh);
    App.serviceRuntimeVersion.addListener(_handleLocalDataRefresh);
    _foldersSubscription = _favoritesManager.allFoldersStream.listen(
      _handleFoldersChanged,
    );
    unawaited(loadLocalFavoritesSort().then((sort) {
      if (!mounted || sort == _favoritesSort) return;
      setState(() => _favoritesSort = sort);
    }));
    _loadFolders();
  }

  @override
  void dispose() {
    ComicSource.availabilityChanges.removeListener(_handleSourceAvailability);
    App.localDataVersion.removeListener(_handleLocalDataRefresh);
    App.serviceConfigVersion.removeListener(_handleLocalDataRefresh);
    App.serviceRuntimeVersion.removeListener(_handleLocalDataRefresh);
    _foldersSubscription?.cancel();
    _groupsSubscription?.cancel();
    _panel.dispose();
    _foldersScrollController.dispose();
    // 离开收藏页（State 销毁）：顶栏放大镜回到全局搜索（124 §124.10 F2）。
    MainFavoritesPage._currentSearchFolder = null;
    // 滚停恢复计时不能留到 dispose 之后（否则会碰已销毁的 State）。
    _autoUpdateScrollResumeTimer?.cancel();
    _autoUpdateScrollResumeTimer = null;
    // 后台自动更新：只清空尚未开始的排队条目，在跑的那一条自然结束。
    _autoUpdateQueue.dispose();
    super.dispose();
  }

  void _handleSourceAvailability() {
    if (!mounted) return;
    setState(() {
      // 源可能被停用，也可能因 R18 开关关闭而不再列出；两种情况都要清理当前
      // 选择并回退到网络源列表，不能留下「列表没有该源、内容区还显示它」。
      if (_selectedNetworkSource?.isEnabled == false ||
          _selectedNetworkSource?.isListed == false) {
        _selectedNetworkSource = null;
        _restoreNetworkSourcesExpandedAfterLeavingSource();
      }
    });
  }

  void _handleLocalDataRefresh() {
    _silentRefreshDepth++;
    unawaited(
      _loadFolders(quiet: true).whenComplete(() {
        _silentRefreshDepth--;
      }),
    );
  }

  void _handleFoldersChanged(List<FavGroup> groups) {
    if (!mounted || _isRemoteView) {
      return;
    }
    final folders = groups.map((group) => group.name).toList();
    setState(() {
      _loading = false;
      _loadIssue = null;
      _cacheFolderCounts(folders);
      // 后台静默刷新期间（如下载完成触发 localDataVersion 变化）经
      // allFoldersStream 发出的旁路通知同样不重置抽屉展开状态。
      _applyFolders(folders, quiet: _silentRefreshDepth > 0);
    });
  }

  void _cacheFolderCounts(List<String> folders) {
    _folderCounts
      ..clear()
      ..addEntries(
        folders.map(
          (folder) => MapEntry(folder, _favoritesManager.count(folder)),
        ),
      );
  }

  Future<void> _loadFolders({
    String? preferredFolder,
    bool collapseDrawer = false,
    bool forceRemoteRefresh = false,
    bool quiet = false, // 静默刷新时跳过展开状态重置
  }) async {
    if (_isRemoteView) {
      await _loadRemoteFolders(
        preferredFolder: preferredFolder,
        collapseDrawer: collapseDrawer,
        forceRemoteRefresh: forceRemoteRefresh,
        quiet: quiet,
      );
      return;
    }
    await _favoritesManager.init();
    await _loadGroups(quiet: quiet);
    if (await LocalLibraryManager().shouldUseDirectCurrentDownloadManager()) {
      await DownloadManager().init();
    }
    if (!mounted) {
      return;
    }
    final folders = List<String>.from(_favoritesManager.folderNames);
    setState(() {
      _loading = false;
      _loadIssue = null;
      _cacheFolderCounts(folders);
      _applyFolders(
        folders,
        preferredFolder: preferredFolder,
        collapseDrawer: collapseDrawer,
        quiet: quiet,
      );
    });
  }

  Future<void> _loadRemoteFolders({
    String? preferredFolder,
    bool collapseDrawer = false,
    bool forceRemoteRefresh = false,
    bool quiet = false, // 静默刷新时跳过展开状态重置
  }) async {
    final remoteAvailable = await _checkRemoteAvailability();
    if (!remoteAvailable) {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _folders = const <String>[];
        _remoteFolderItems.clear();
        _folderCounts.clear();
        _currentFolder = null;
        _loadIssue = '远程加载失败'.tl;
        _contentVersion++;
      });
      return;
    }
    final client = _remoteClient;
    if (client == null) {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _loadIssue = '远程加载失败'.tl;
      });
      return;
    }
    try {
      final folders = await client.fetchFavoriteFolders();
      final nextItems = <String, List<RemoteFavoriteItem>>{};
      for (final folder in folders) {
        nextItems[folder.name] =
            await client.fetchFavoritesInFolder(folder.name);
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _loadIssue = null;
        _remoteFolderItems
          ..clear()
          ..addAll(nextItems);
        _folderCounts
          ..clear()
          ..addEntries(
            folders.map((folder) => MapEntry(folder.name, folder.count)),
          );
        _applyFolders(
          folders.map((folder) => folder.name).toList(growable: false),
          preferredFolder: preferredFolder,
          collapseDrawer: collapseDrawer,
          quiet: quiet,
        );
      });
    } on RemoteLibraryRequestException catch (e) {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _loadIssue = e.statusCode == 404 ? '服务端不支持'.tl : '远程加载失败'.tl;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _loadIssue = '远程加载失败'.tl;
      });
    }
  }

  Future<bool> _checkRemoteAvailability() async {
    final normalizedAddress = normalizeRemoteServerAddressValue(
      appdata.settings[remoteServerAddressSettingIndex],
    );
    if (normalizedAddress.isEmpty) {
      return false;
    }
    try {
      final snapshot = await RemoteRuntimeServiceDataSource().fetchSnapshot();
      return snapshot.connectionState == ServiceConnectionState.online;
    } catch (_) {
      return false;
    }
  }

  Future<void> _setView(FavoritesView nextView) async {
    if (_view == nextView) {
      return;
    }
    setState(() {
      _view = nextView;
      _foldersExpanded = nextView == FavoritesView.remote;
      _FavoritesPageSession.foldersExpanded = _foldersExpanded;
      _loading = true;
      _loadIssue = null;
    });
    appdata.settings[favoritesLibraryViewSettingIndex] =
        _favoritesViewToSetting(nextView);
    await appdata.updateSettings();
    await _loadFolders();
  }

  void _triggerManualRemoteRefresh() {
    final now = DateTime.now();
    final lastTriggeredAt = _lastManualRemoteRefreshAt;
    if (lastTriggeredAt != null &&
        now.difference(lastTriggeredAt) < const Duration(milliseconds: 1500)) {
      return;
    }
    _lastManualRemoteRefreshAt = now;
    setState(() {
      _loading = true;
    });
    unawaited(_loadFolders(forceRemoteRefresh: true));
  }

  // ══════════════════════════════════════════════════════════════════════════
  // 分组（本地视图）
  // ══════════════════════════════════════════════════════════════════════════

  /// 读取分组快照。
  ///
  /// 只在**首次进入**与**结构提交事件**时调用；切组不走这里（切组只改
  /// `_selectedGroupId`，不重读、不 init 两库、不全局 refresh）。
  Future<void> _loadGroups({bool quiet = false}) async {
    if (!mounted || _groupRecoveryRetrying) return;
    _groupsSubscription ??= FavoriteGroupUiBridge.snapshots.listen((snapshot) {
      if (!mounted) return;
      _applyGroupsSnapshot(snapshot);
    });
    if (_groupsSnapshot == null) {
      setState(() {
        _groupLoading = true;
        _groupIssue = null;
      });
    }
    try {
      await FavoriteGroupUiBridge.ensureReady();
      final snapshot = FavoriteGroupUiBridge.snapshot;
      if (!mounted) return;
      if (snapshot == null) {
        setState(() {
          _groupLoading = false;
          _groupIssue = '收藏分组还没有准备好';
        });
        return;
      }
      _applyGroupsSnapshot(snapshot);
    } on LocalFavoriteGroupException catch (e) {
      if (!mounted) return;
      setState(() {
        _groupLoading = false;
        _groupIssue = e.message.trim().isEmpty ? '收藏分组读取失败' : e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _groupLoading = false;
        _groupIssue = '收藏分组读取失败：$e';
      });
    }
  }

  Future<void> _retryGroups() async {
    if (!mounted || _groupRecoveryRetrying) return;
    setState(() {
      _groupRecoveryRetrying = true;
      _groupLoading = true;
      _groupIssue = null;
      _groupRecoveryIssue = null;
    });
    try {
      await FavoriteGroupUiBridge.retryRecovery();
      if (!mounted) return;
      final snapshot = FavoriteGroupUiBridge.snapshot;
      if (snapshot == null || snapshot.restricted) {
        final reason = FavoriteGroupUiBridge.restrictionReason?.trim();
        final issue = reason == null || reason.isEmpty
            ? '收藏分组恢复未完成，请重试'
            : '收藏分组恢复未完成：$reason';
        _groupRecoveryRetrying = false;
        _groupRecoveryIssue = issue;
        setState(() {
          _groupLoading = false;
          _groupIssue = issue;
        });
        return;
      }
      _groupRecoveryRetrying = false;
      _applyGroupsSnapshot(snapshot);
    } on LocalFavoriteGroupException catch (error) {
      if (!mounted) return;
      final reason =
          error.message.trim().isEmpty ? error.code : error.message.trim();
      final opId = error.opId;
      final issue = '收藏分组恢复失败'
          '${opId == null ? '' : '（op=$opId）'}：$reason';
      _groupRecoveryRetrying = false;
      _groupRecoveryIssue = issue;
      setState(() {
        _groupLoading = false;
        _groupIssue = issue;
      });
    } catch (error) {
      if (!mounted) return;
      final restriction = FavoriteGroupUiBridge.restrictionReason?.trim();
      final issue = restriction == null || restriction.isEmpty
          ? '收藏分组恢复失败：$error'
          : '收藏分组恢复失败：$restriction';
      _groupRecoveryRetrying = false;
      _groupRecoveryIssue = issue;
      setState(() {
        _groupLoading = false;
        _groupIssue = issue;
      });
    } finally {
      _groupRecoveryRetrying = false;
    }
  }

  void _applyGroupsSnapshot(FavoriteGroupUiSnapshot snapshot) {
    var nextSelected = _selectedGroupId;
    // 选中组不在了（被删/被合并）→ 回到默认组。这是**唯一**的自动改选，
    // 不在别处"顺手"把用户拉回默认组。
    if (nextSelected == null || snapshot.groupById(nextSelected) == null) {
      nextSelected = snapshot.defaultGroupId;
    }
    setState(() {
      _groupsSnapshot = snapshot;
      _selectedGroupId = nextSelected;
      _groupLoading = _groupRecoveryRetrying;
      if (!snapshot.restricted) _groupRecoveryIssue = null;
      // 受限（pending 未恢复／sidecar 打不开／根切换中）不是"空库"：必须显示
      // 原因与重试，否则用户会以为收藏分组数据丢了。
      _groupIssue = snapshot.restricted
          ? (_groupRecoveryIssue ??
              FavoriteGroupUiBridge.restrictionReason ??
              '收藏分组暂不可用，请重试')
          : null;
      _FavoritesPageSession.currentGroupId = nextSelected;
    });
  }

  FavoriteGroupUiSnapshot? get _snapshot => _groupsSnapshot;

  /// 当前组的夹（快照给出的顺序与数量，页面不再查库）。
  List<FavoriteGroupFolder> _foldersForGroup(String groupId) {
    final snapshot = _snapshot;
    if (snapshot == null) return const [];
    return [
      for (final folder in snapshot.foldersOf(groupId))
        FavoriteGroupFolder(
          folderName: folder.folderName,
          count: snapshot.countOf(folder.folderName),
        ),
    ];
  }

  /// pager 需要的组段落。
  List<FavoriteGroupSection> _groupSections() {
    final snapshot = _snapshot;
    if (snapshot == null) return const [];
    return [
      for (final group in snapshot.groups)
        FavoriteGroupSection(
          groupId: group.groupId,
          label: group.displayName,
          isDefault: group.isDefault,
          folders: _foldersForGroup(group.groupId),
        ),
    ];
  }

  void _selectGroup(String groupId) {
    // 网络源展开态下点分组 chip 行：**先恢复收起态，再切组**（81 号计划）。
    //
    // 用户原话："点击下面的本地收藏夹分组也可以恢复相当于点击按钮"。两个动作
    // 必须**同时**生效：用户点的是「分类-作者」，收起后停在该组才符合直觉；
    // 只收起不切组会让人以为"点了没反应"（计划 §4 P1 的明确取舍）。
    //
    // 这里放在同值早退**之前**：chip 的 `onSelected` 在点当前组时不下发
    // （`favorite_group_tab_strip.dart` 的 no-op 分支），所以能进到本方法的
    // 一定是"换了组"或横滑换组 —— 早退不会吞掉"只收起"这个需求，因为那种
    // 情况本来就不该有回调。
    final collapsingNetworkSources = _networkSourcesExpanded;
    if (_selectedGroupId == groupId && !collapsingNetworkSources) return;
    setState(() {
      _setNetworkSourcesExpanded(false);
      _selectedGroupId = groupId;
      _FavoritesPageSession.currentGroupId = groupId;
      // 夹内容页是否退出由用户决定：不因为切组就把正在看的夹关掉。
    });
  }

  /// 包一次结构操作：置忙、await、失败提示、成功后按快照刷新。
  ///
  /// **成功判定严格依赖 `await` 的完成**：没有持久完成就报成功，重启后用户会
  /// 看到数据没变（或半截结果）。
  Future<bool> _runGroupOperation(
    Future<void> Function() operation, {
    required String failureLabel,
    String? successMessage,
  }) async {
    if (_groupStructureBusy) return false;
    if (_groupsSnapshot?.restricted ?? false) {
      // 受限时数据层会拒绝写入；这里先给出可读原因，避免走到一半才失败。
      showFavoriteGroupMessage(
        context,
        FavoriteGroupUiBridge.restrictionReason ?? '收藏分组暂不可用，请重试',
      );
      return false;
    }
    setState(() => _groupStructureBusy = true);
    var ok = false;
    try {
      await operation();
      ok = true;
    } on LocalFavoriteGroupException catch (e) {
      if (mounted) {
        showFavoriteGroupMessage(
          context,
          '$failureLabel：${favoriteGroupErrorText(e)}',
        );
      }
      return false;
    } catch (e) {
      if (mounted) {
        showFavoriteGroupMessage(context, '$failureLabel：$e');
      }
      return false;
    } finally {
      if (mounted) setState(() => _groupStructureBusy = false);
    }
    if (!mounted) return ok;
    final snapshot = FavoriteGroupUiBridge.snapshot;
    if (snapshot != null) _applyGroupsSnapshot(snapshot);
    if (successMessage != null) {
      showFavoriteGroupMessage(context, successMessage);
    }
    return ok;
  }

  Future<void> _createGroup() async {
    final name = await showFavoriteGroupNameDialog(
      context,
      title: '新建分组',
      nameLabel: '分组名称',
      confirmLabel: '新建',
    );
    if (name == null || !mounted) return;
    await _commitCreateGroup(name);
  }

  /// 真正建组（名字已经拿到）。与 [_createGroup] 拆开是为了让「新建」两档弹层
  /// 与旧的单档对话框**共用同一段执行逻辑**，不出现两套成功判定。
  Future<void> _commitCreateGroup(String name) async {
    String? createdId;
    final ok = await _runGroupOperation(
      () async {
        createdId = await FavoriteGroupUiBridge.createGroup(name);
      },
      failureLabel: '新建分组失败',
    );
    if (!ok || !mounted) return;
    // 新建成功后切到新组：用户刚建它，显然想往里放东西。
    final id = createdId;
    if (id != null) _selectGroup(id);
    showFavoriteGroupMessage(context, '已新建分组「$name」');
  }

  Future<void> _renameGroup(String groupId) async {
    final snapshot = _snapshot;
    final group = snapshot?.groupById(groupId);
    if (group == null) return;
    final name = await showFavoriteGroupNameDialog(
      context,
      title: group.isDefault ? '重命名默认组' : '重命名分组',
      // 默认组也是"分组"，标签不跟着 title 变成"组名称"，避免同一实体两种叫法。
      nameLabel: '分组名称',
      initialValue: group.displayName,
      confirmLabel: '保存',
    );
    if (name == null || !mounted || name == group.displayName) return;
    final ok = await _runGroupOperation(
      () => FavoriteGroupUiBridge.renameGroup(groupId, name),
      failureLabel: '重命名失败',
    );
    if (ok && mounted) {
      showFavoriteGroupMessage(context, '已重命名为「$name」');
    }
  }

  Future<void> _deleteGroup(String groupId) async {
    final snapshot = _snapshot;
    final group = snapshot?.groupById(groupId);
    if (group == null) return;
    if (group.isDefault) {
      // 默认组的删除入口本身就不给，这里再兜一层，避免任何调用路径绕过。
      showFavoriteGroupMessage(context, '默认分组不能删除');
      return;
    }
    final defaultName = snapshot?.defaultGroup?.displayName ?? '默认';
    final confirmed = await confirmDeleteFavoriteGroup(
      context,
      displayName: group.displayName,
      folderCount: group.folderCount,
      defaultGroupName: defaultName,
    );
    if (!confirmed || !mounted) return;
    final ok = await _runGroupOperation(
      () => FavoriteGroupUiBridge.deleteGroup(groupId),
      failureLabel: '删除分组失败',
    );
    if (!ok || !mounted) return;
    final next = _snapshot;
    // 删的是当前组 → 明确切到默认组（不靠快照回调的兜底顺序猜）。
    if (_selectedGroupId == groupId) {
      _selectGroup(next?.defaultGroupId ?? '');
    }
    showFavoriteGroupMessage(
      context,
      group.folderCount == 0
          ? '已删除分组「${group.displayName}」'
          : '已删除分组「${group.displayName}」，'
              '${group.folderCount} 个收藏夹已迁回「$defaultName」',
    );
  }

  Future<void> _reorderGroups() async {
    final snapshot = _snapshot;
    if (snapshot == null || snapshot.groups.isEmpty) return;
    final ordered = await Navigator.of(context).push<List<String>>(
      MaterialPageRoute(
        builder: (_) => _FavoriteGroupsReorderPage(
          groups: [
            for (final group in snapshot.groups)
              (groupId: group.groupId, label: group.displayName),
          ],
        ),
      ),
    );
    if (ordered == null || !mounted) return;
    final ok = await _runGroupOperation(
      () => FavoriteGroupUiBridge.reorderGroups(ordered),
      failureLabel: '分组排序保存失败',
    );
    if (ok && mounted) showFavoriteGroupMessage(context, '分组顺序已保存');
  }

  /// 移动收藏夹到另一个组。
  ///
  /// [fromGroupId] 是**这些夹当前所属的组**（用于在选择器里把它标成"当前组"
  /// 并排除掉）。空组「移入」时传 null：那些夹来自别的组，当前组恰恰是合法
  /// 目标，不能排除。
  Future<void> _moveFolders(List<String> folderNames,
      {String? fromGroupId}) async {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    final sourceGroupId = fromGroupId;
    final targetGroupId = await showFavoriteGroupTargetPicker(
      context,
      groups: [
        for (final group in snapshot.groups)
          (
            groupId: group.groupId,
            displayName: group.displayName,
            isDefault: group.isDefault,
          ),
      ],
      title: folderNames.length == 1
          ? '移动「${folderNames.single}」到'
          : '移动 ${folderNames.length} 个收藏夹到',
      // 只有"夹本来就在当前组"时才把当前组排除（移到自己没有意义）；
      // 空组移入时当前组正是目标，必须可选。
      excludeGroupId: sourceGroupId,
      currentGroupId: sourceGroupId,
    );
    if (targetGroupId == null || !mounted) return;
    await _moveFoldersTo(folderNames, targetGroupId);
  }

  /// 就地选目标态的执行入口：目标组已由用户在分组栏选好，直接执行。
  ///
  /// 与 [_moveFolders] 共用同一段执行/提示逻辑（[_moveFoldersTo]），只是跳过
  /// 选择器 —— 这就是「不弹任何面板、就地选目标」的落点。
  Future<void> _moveFoldersTo(
      List<String> folderNames, String targetGroupId) async {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    final targetName = snapshot.groupById(targetGroupId)?.displayName ?? '目标分组';
    final ok = await _runGroupOperation(
      () => FavoriteGroupUiBridge.moveFolders(
        folders: folderNames,
        targetGroupId: targetGroupId,
      ),
      failureLabel: '移动收藏夹失败',
    );
    if (ok && mounted) {
      showFavoriteGroupMessage(
        context,
        folderNames.length == 1
            ? '「${folderNames.single}」已移动到「$targetName」'
            : '${folderNames.length} 个收藏夹已移动到「$targetName」',
      );
    }
  }

  /// 复制收藏夹到目标组。
  ///
  /// 逐个夹顺序提交：单个夹的重试复用**同一个 opId**，所以中途失败重试不会
  /// 造出第二份副本；已成功的夹不再重复复制。数据层负责唯一命名，UI 不自造名字。
  Future<void> _copyFolders(List<String> folderNames) async {
    if (_groupStructureBusy || _snapshot == null || folderNames.isEmpty) return;
    setState(() => _groupStructureBusy = true);
    try {
      await _copyFoldersWhileBusy(folderNames);
    } finally {
      if (mounted) setState(() => _groupStructureBusy = false);
    }
  }

  Future<void> _copyFoldersWhileBusy(List<String> folderNames) async {
    final snapshot = _snapshot;
    if (snapshot == null || folderNames.isEmpty) return;
    final targetGroupId = await showFavoriteGroupTargetPicker(
      context,
      groups: [
        for (final group in snapshot.groups)
          (
            groupId: group.groupId,
            displayName: group.displayName,
            isDefault: group.isDefault,
          ),
      ],
      title: folderNames.length == 1
          ? '复制「${folderNames.single}」到'
          : '复制 ${folderNames.length} 个收藏夹到',
      currentGroupId: _selectedGroupId,
    );
    if (targetGroupId == null || !mounted) return;
    await _copyFoldersToWhileBusy(folderNames, targetGroupId);
  }

  /// 就地选目标态的执行入口：目标组已由用户在分组栏选好，直接执行。
  Future<void> _copyFoldersTo(
      List<String> folderNames, String targetGroupId) async {
    if (_groupStructureBusy || _snapshot == null || folderNames.isEmpty) return;
    setState(() => _groupStructureBusy = true);
    try {
      await _copyFoldersToWhileBusy(folderNames, targetGroupId);
    } finally {
      if (mounted) setState(() => _groupStructureBusy = false);
    }
  }

  /// 已确定目标组的复制执行体（选择器之前的那半段不再重复）。
  Future<void> _copyFoldersToWhileBusy(
      List<String> folderNames, String targetGroupId) async {
    final snapshot = _snapshot;
    if (snapshot == null || folderNames.isEmpty) return;
    void showCopyMessage(String message,
        {OperationFeedbackStatus status = OperationFeedbackStatus.success}) {
      if (!mounted) return;
      // 收藏 tab 没有 Scaffold，SnackBar 会丢/串到已下载页；统一走 Overlay。
      showOperationFeedback(context, message,
          kind: OperationFeedbackKind.localFavorite, status: status);
    }

    final targetName = snapshot.groupById(targetGroupId)?.displayName ?? '目标分组';

    final failures = <String>[];
    final created = <String>[];
    for (final folder in folderNames) {
      if (!mounted) return;
      // opId 在这里生成并**固定**：重试同一夹时复用，不会多造副本。
      final opId = 'copy-folder-ui-'
          '${DateTime.now().microsecondsSinceEpoch}-'
          '${folder.hashCode.toUnsigned(32)}';
      final token = LocalFavoriteOperationToken();
      var done = false;
      while (!done) {
        if (!mounted) return;
        // prepare 之前允许取消；之后唯一操作是关闭进度层，copy Future 继续等待并负责反馈。
        final progress =
            ValueNotifier<(int, int, bool)>((0, 0, token.canCancel));
        var dialogClosed = false;
        var progressDisposed = false;
        final phaseRefresh = Timer.periodic(
          const Duration(milliseconds: 40),
          (_) {
            if (progressDisposed || dialogClosed) return;
            final current = progress.value;
            final canCancel = token.canCancel;
            if (current.$3 != canCancel) {
              progress.value = (current.$1, current.$2, canCancel);
            }
          },
        );
        final progressNavigator = Navigator.of(context, rootNavigator: true);
        late final DialogRoute<void> progressDialogRoute;
        void closeProgressDialog() {
          dialogClosed = true;
          phaseRefresh.cancel();
          if (progressDialogRoute.isActive && progressNavigator.mounted) {
            progressNavigator.removeRoute(progressDialogRoute);
          }
          if (!progressDisposed) {
            progressDisposed = true;
            progress.dispose();
          }
        }

        progressDialogRoute = DialogRoute<void>(
          context: context,
          barrierDismissible: false,
          barrierColor:
              Theme.of(context).dialogTheme.barrierColor ?? Colors.black54,
          barrierLabel:
              MaterialLocalizations.of(context).modalBarrierDismissLabel,
          themes: InheritedTheme.capture(
            from: context,
            to: progressNavigator.context,
          ),
          builder: (dialogContext) => ValueListenableBuilder<(int, int, bool)>(
            valueListenable: progress,
            builder: (context, value, _) => FavoriteGroupProgressDialog(
              title: '正在复制「$folder」',
              progress: value.$2 == 0 ? null : value.$1 / value.$2,
              canCancel: value.$3,
              onCancel: () => token.cancel(),
              onContinueInBackground: closeProgressDialog,
              statusText: value.$3
                  ? '正在准备（${value.$1}/${value.$2}）'
                  : '已开始写入，可离开本页，操作会继续完成',
            ),
          ),
        );
        unawaited(
          progressNavigator.push<void>(progressDialogRoute).then<void>(
                (_) {},
                onError: (Object error, StackTrace stackTrace) {},
              ),
        );

        var ok = false;
        try {
          await FavoriteGroupUiBridge.copyFolder(
            folder,
            targetGroupId: targetGroupId,
            opId: opId,
            token: token,
            onProgress: (completed, total) {
              if (progressDisposed || dialogClosed) return;
              progress.value = (completed, total, token.canCancel);
            },
          );
          ok = true;
        } on LocalFavoriteGroupException catch (e) {
          showCopyMessage(
            '复制「$folder」失败：${favoriteGroupErrorText(e)}',
            status: OperationFeedbackStatus.failed,
          );
        } catch (e) {
          showCopyMessage('复制「$folder」失败：$e',
              status: OperationFeedbackStatus.failed);
        } finally {
          closeProgressDialog();
        }
        if (!mounted) {
          if (ok) showCopyMessage('已复制到「$targetName」');
          return;
        }

        if (ok) {
          created.add(folder);
          final snapshotNow = _snapshot;
          if (snapshotNow != null) _applyGroupsSnapshot(snapshotNow);
          done = true;
          break;
        }
        // 用户已在 prepare 前取消：不提示成功，也不继续重试这个夹。
        if (token.isCancelled) {
          failures.add(folder);
          done = true;
          continue;
        }
        // 失败后询问重试；用户放弃则记录并继续下一个夹。
        final retry = await _askRetryCopy(folder);
        if (retry != true) {
          failures.add(folder);
          done = true;
        }
      }
    }
    if (!mounted) return;
    if (failures.isEmpty) {
      showCopyMessage(
        folderNames.length == 1
            ? '已复制到「$targetName」'
            : '${folderNames.length} 个收藏夹已复制到「$targetName」',
      );
    } else {
      showCopyMessage(
        '有 ${failures.length} 个收藏夹未复制成功：${failures.join('、')}',
        status: OperationFeedbackStatus.failed,
      );
    }
    if (created.isNotEmpty) {
      // 复制会新增夹：切到目标组，让用户立刻看到结果。
      _selectGroup(targetGroupId);
    }
  }

  Future<bool?> _askRetryCopy(String folder) {
    return showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('复制「$folder」未完成'),
        content: const Text('可以重试：重试会继续同一个操作，不会产生第二份副本。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('放弃'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('重试'),
          ),
        ],
      ),
    );
  }

  Future<void> _deleteFolders(List<String> folderNames) async {
    if (folderNames.isEmpty || _groupStructureBusy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(folderNames.length == 1
            ? '删除收藏夹「${folderNames.single}」'
            : '删除 ${folderNames.length} 个收藏夹'),
        content: const Text('收藏夹本身会被删除，其中的漫画仍保留在「已下载」与搜索里。'),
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
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    if (_groupStructureBusy) {
      showFavoriteGroupMessage(context, '收藏分组操作正在进行，请稍后重试');
      return;
    }

    setState(() => _groupStructureBusy = true);
    final failures = <String>[];
    try {
      for (final folder in folderNames) {
        try {
          await _favoritesManager.deleteFolder(folder);
        } catch (_) {
          failures.add(folder);
        }
      }
    } finally {
      if (mounted) setState(() => _groupStructureBusy = false);
    }
    final message = failures.isEmpty
        ? (folderNames.length == 1
            ? '已删除收藏夹'
            : '已删除 ${folderNames.length} 个收藏夹')
        : '${failures.length} 个收藏夹未删除：${failures.join('、')}';
    if (!mounted) return;
    final snapshot = FavoriteGroupUiBridge.snapshot;
    if (snapshot != null) _applyGroupsSnapshot(snapshot);
    showFavoriteGroupMessage(context, message,
        status: failures.isEmpty
            ? OperationFeedbackStatus.success
            : OperationFeedbackStatus.failed);
  }

  Future<void> _renameFolder(String folderName) async {
    final name = await showFavoriteGroupNameDialog(
      context,
      title: '重命名收藏夹',
      nameLabel: '收藏夹名称',
      initialValue: folderName,
      confirmLabel: '保存',
    );
    if (name == null || !mounted || name == folderName) return;
    final ok = await _runGroupOperation(
      // 同上：manager.rename 已转发到组服务，会同步维护 binding 与 folder_sync。
      () => _favoritesManager.rename(folderName, name),
      failureLabel: '重命名收藏夹失败',
    );
    if (!ok || !mounted) return;
    if (_currentFolder == folderName) {
      setState(() {
        _currentFolder = name;
        _FavoritesPageSession.currentFolder = name;
      });
    }
    showFavoriteGroupMessage(context, '已重命名为「$name」');
  }

  Future<void> _createFolderInGroup(String groupId) async {
    final snapshot = _snapshot;
    final result = await showFavoriteFolderNameDialog(
      context,
      // 初始归属 = 当前组；用户点「切换」后以返回值里的 groupId 为准。
      initialGroupId: groupId,
      groupLabel: snapshot?.groupById(groupId)?.displayName ?? '当前',
      groups: [
        for (final group in snapshot?.groups ?? const <FavoriteGroupUiGroup>[])
          (groupId: group.groupId, displayName: group.displayName),
      ],
    );
    if (result == null || !mounted) return;
    await _commitCreateFolder(result);
  }

  /// 真正建夹（名字与归属都已经拿到）。
  ///
  /// 与 [_createFolderInGroup] 拆开，是为了让「新建」两档弹层里的收藏夹档也能
  /// 走同一段落库逻辑（含"新建后直接打开它"），而不必复制一遍。
  Future<void> _commitCreateFolder(FavoriteFolderNameResult result) async {
    final name = result.name;
    final ok = await _runGroupOperation(
      // 新夹落到**用户最终选定的组**（可能经「切换」改过），所以用返回值里的
      // groupId，而不是入口参数。target 用默认的 current：收藏页新建夹一直写在
      // 当前库，不提供"原应用"选项。
      () => _favoritesManager.createFolder(
        name,
        FavoriteFolderCreateTarget.current,
        result.groupId,
      ),
      failureLabel: '新建收藏夹失败',
    );
    if (!ok || !mounted) return;
    // 新建后直接打开它：新建夹的目的就是往里放漫画。
    _openFolder(name);
    showFavoriteGroupMessage(context, '已新建收藏夹「$name」');
  }

  /// 打开夹内容页（保持既有内嵌 `ComicsPageView` 语义与 per-folder 滚动）。
  void _openFolder(String folderName) {
    final snapshot = _snapshot;
    final groupId = snapshot?.groupIdOfFolder(folderName) ?? _selectedGroupId;
    setState(() {
      _currentFolder = folderName;
      _currentFolderGroupId = groupId;
      _selectedNetworkSource = null;
      _foldersExpanded = false;
      _FavoritesPageSession.currentFolder = folderName;
      _FavoritesPageSession.foldersExpanded = false;
      if (groupId != null && groupId != _selectedGroupId) {
        // 从其它组进来的夹：把组选择一并切过去，页签与内容才不会分叉。
        _selectedGroupId = groupId;
        _FavoritesPageSession.currentGroupId = groupId;
      }
      _selectedComics.clear();
      _contentVersion++;
    });
  }

  /// 应用一份夹名列表。
  ///
  /// **本地视图不再用这里的夹列表做数据源**：组的夹来自 `FavoriteGroupUiBridge`
  /// 快照，`_folders` 只保留给远程视图（远程库没有分组概念）。这里仍保留"当前
  /// 夹是否还存在"的判定，因为从搜索结果直接进夹时不会经过组页。
  ///
  /// 注意不要在这里 `init` 两库或全局 refresh：静默刷新路径（`quiet: true`）会被
  /// 下载完成等高频事件触发。
  void _applyFolders(
    List<String> folders, {
    String? preferredFolder,
    bool collapseDrawer = false,
    bool quiet = false, // 静默刷新时跳过展开状态重置
  }) {
    _folders = folders;

    final candidateFolder =
        preferredFolder ?? _FavoritesPageSession.currentFolder;
    // 本地视图下"夹是否存在"以组快照为准，避免两套真源给出不同答案。
    final knownFolders = _isRemoteView
        ? folders
        : (_snapshot?.folders.map((f) => f.folderName).toSet() ??
            folders.toSet());
    if (candidateFolder != null && knownFolders.contains(candidateFolder)) {
      _currentFolder = candidateFolder;
    } else {
      _currentFolder = null;
    }

    // quiet=true 时（后台静默刷新）：完全保留当前展开状态，不重置。
    if (!quiet) {
      if (_currentFolder == null) {
        if (_isRemoteView) {
          // 远程逐字保持旧语义（原文 `if (_isRemoteView || wasOnFolder)` 在
          // `_isRemoteView` 下恒赋 true）：夹列表页恒展开。
          _foldersExpanded = true;
        }
        // 本地视图**不改** `_foldersExpanded`：本地没有"收起"这一态，抽屉
        // 可见性由 `_drawerVisible` 决定（见该 getter）。这里再置位会造成
        // "状态说收起、界面却展开"的分叉。
      } else if (_isRemoteView && (collapseDrawer || preferredFolder != null)) {
        // 本地视图下 `collapseDrawer` 是 no-op：打开夹后靠面包屑返回，抽屉
        // 不是一层浮层，收起它只会让整页空掉。
        _foldersExpanded = false;
      } else {
        _foldersExpanded = _FavoritesPageSession.foldersExpanded;
      }
    }

    _FavoritesPageSession.currentFolder = _currentFolder;
    _FavoritesPageSession.foldersExpanded = _foldersExpanded;
    _selectedComics.clear();
    _contentVersion++;
  }

  /// 是否还有任何可展示的内容。
  ///
  /// 本地视图的夹现在来自组快照（`_folders` 只服务远程视图与旧路径），所以
  /// 这里必须把快照里的夹也算进来，否则本地有夹时抽屉会被判成"没内容"而
  /// 无法展开。
  bool get _hasAnyItems =>
      _folders.isNotEmpty ||
      (_snapshot?.folders.isNotEmpty ?? false) ||
      ComicSource.listedSources.any((s) => s.favoriteData != null);

  void _toggleFolders() {
    // 本地视图恒展开，顶栏的展开/收起不再有效（本地也没有"收起"这一态）。
    if (!_isRemoteView) return;
    if (!_hasAnyItems) return;
    setState(() {
      _foldersExpanded = !_foldersExpanded;
      _FavoritesPageSession.foldersExpanded = _foldersExpanded;
    });
  }

  /// 进入某个网络源：视作用户在「当前网络区形态」下做出了选择。
  ///
  /// 进入时仍**自动收起**（81 号计划 §4 P0：展开区会把下面内容顶掉）；但同时
  /// 记下进入前用户把网络区留在哪一态，返回时恢复（本计划 §14）。
  void _openNetworkSource(ComicSource src) {
    setState(() {
      _networkSourcesExpandedBeforeEnter = _networkSourcesExpanded;
      _setNetworkSourcesExpanded(false);
      _selectedNetworkSource = src;
      _currentFolder = null;
      _foldersExpanded = false;
      _FavoritesPageSession.foldersExpanded = false;
    });
  }

  /// 离开当前网络源、回到网络源列表时，把网络区恢复为进入前那一态。
  ///
  /// 所有退出路径都应经过这里（`_exitNetworkSource`、`_handleSourceAvailability`）。
  /// 只读不写 `_networkSourcesExpandedBeforeEnter`：返回值只由用户动作或下一次
  /// 进入更新，保留它能避免 State 重建后或重复清理调用把恢复答案抹掉。
  void _restoreNetworkSourcesExpandedAfterLeavingSource() {
    _setNetworkSourcesExpanded(_networkSourcesExpandedBeforeEnter);
  }

  /// 从某个网络源的文件夹列表退回网络源列表。
  /// 由 `NetworkFavoriteWidget` 在系统返回时调用（源的选择状态存在这里，
  /// 子组件无法自行清除）。
  void _exitNetworkSource() {
    if (_selectedNetworkSource == null) return;
    setState(() {
      _selectedNetworkSource = null;
      _currentFolder = null;
      _foldersExpanded = true;
      _FavoritesPageSession.currentFolder = null;
      _FavoritesPageSession.foldersExpanded = true;
      _restoreNetworkSourcesExpandedAfterLeavingSource();
    });
  }

  /// 操作区「新建」：远程视图建远程夹，本地视图弹**两档**弹层（收藏夹 / 分组）。
  ///
  /// 本地视图不再用旧 `CreateFolderDialog`（它只落 legacy 表、不认识组）；新夹
  /// 的组归属必须走组服务，否则新建后会被当成默认组成员。
  ///
  /// 「新建」现在是**两档入口**（用户原话「搜索旁边的新建，它不是要我说的两档
  /// 操作模式吗」）：一个弹层里用分段控件切「收藏夹 / 分组」，各自只显示属于
  /// 自己的字段。建分组原来藏在分组管理菜单里，现在两个入口合成一个——菜单里
  /// 那一项仍保留，免得用户习惯被打断。
  Future<void> _createFolder() async {
    if (_isRemoteView) {
      final controller = TextEditingController();
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('新建文件夹'.tl),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: InputDecoration(
              border: const OutlineInputBorder(),
              labelText: '名称'.tl,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text('取消'.tl),
            ),
            TextButton(
              onPressed: () async {
                final name = controller.text.trim();
                if (name.isEmpty) {
                  return;
                }
                Navigator.pop(ctx);
                await _remoteClient?.createRemoteFolder(name);
                await _loadFolders(preferredFolder: name, collapseDrawer: true);
              },
              child: Text('确认'.tl),
            ),
          ],
        ),
      );
      return;
    }
    final groupId = _selectedGroupId;
    if (groupId == null) {
      showFavoriteGroupMessage(context, '收藏分组还没准备好，请稍后重试');
      return;
    }
    final snapshot = _snapshot;
    final result = await showFavoriteCreateSheet(
      context,
      // 初始归属 = 当前组；用户在收藏夹档点「切换」后以返回值里的 groupId 为准。
      initialGroupId: groupId,
      groupLabel: snapshot?.groupById(groupId)?.displayName ?? '当前',
      groups: [
        for (final group in snapshot?.groups ?? const <FavoriteGroupUiGroup>[])
          (groupId: group.groupId, displayName: group.displayName),
      ],
    );
    if (result == null || !mounted) return;
    switch (result.kind) {
      case FavoriteCreateKind.folder:
        await _commitCreateFolder(
          FavoriteFolderNameResult(
            name: result.name,
            // 弹层对收藏夹档必定回填 groupId；万一缺了就退回入口参数。
            groupId: result.groupId ?? groupId,
          ),
        );
        return;
      case FavoriteCreateKind.group:
        await _commitCreateGroup(result.name);
        return;
    }
  }

  Future<void> _deleteFolder(String folder) async {
    final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text('删除文件夹'.tl),
            content: Text('确定要删除文件夹 "$folder" 吗？'.tl),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text('取消'.tl),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text('删除'.tl),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed || !mounted) {
      return;
    }
    if (_isRemoteView) {
      await _remoteClient?.deleteRemoteFolder(folder);
      await _loadFolders();
      return;
    }
    // 本地删除必须 await 组服务：旧 `deleteFolder` 是同步的，返回时持久化
    // 未必完成，先报成功会让用户重启后看到夹还在。
    await _deleteFolders([folder]);
  }

  /// 弹出某个夹的菜单，**只返回**用户选中的动作，不执行任何结构操作。
  ///
  /// 拆成"弹"与"执行"两步，是因为菜单的第一项「多选」必须由
  /// `FavoriteGroupPager` 自己处理（它持有 `_selecting` / `_selected` 私有状态，
  /// 页面拿不到）：pager `await` 这个 Future，拿到
  /// [FolderMenuAction.multiSelect] 就自己进多选，其余动作再通过
  /// `onFolderMenuAction` 回到本页的 [_runFolderMenuAction] 执行。
  ///
  /// 菜单由页面弹（而不是 pager）是因为它的其余动作全都要页面状态：快照、结构
  /// 操作执行器、SnackBar 的 mounted context。反过来用 `GlobalKey` 让页面反向
  /// 控制 pager 的状态会把两层耦合成环，这里不做。
  ///
  /// [allowMultiSelect] 只对本地组页为 true：远程视图没有多选，菜单里不能出现
  /// 一项点了没反应的「多选」。
  ///
  /// 这里只收位置、不收夹名：菜单项与具体哪个夹无关（夹名由调用方在拿到动作后
  /// 自己带上），少一个参数就少一处"传了但没用"的噪音。
  Future<FolderMenuAction?> _showFolderMenu(
    Offset position, {
    bool allowMultiSelect = true,
    String? folderName,
    int? folderCount,
  }) async {
    final snapshot = _snapshot;
    final groups = snapshot?.groups ?? const <FavoriteGroupUiGroup>[];
    // 「移动到分组」右侧的小字提示：可选目标组数量（不含当前组）。
    //
    // 这个数只从**已有的组快照**数出来，不碰数据层，所以设计稿里的
    // `.menu__hint`（「3 个可选」）能真实给出，不必省略。
    final moveTargets =
        allowMultiSelect && groups.length > 1 ? groups.length - 1 : 0;
    final currentGroupId =
        folderName == null ? null : snapshot?.groupIdOfFolder(folderName);
    final currentGroupName =
        snapshot?.groupById(currentGroupId ?? _selectedGroupId)?.displayName;
    final action = await showFavoriteMenu<FolderMenuAction>(
      context: context,
      globalPosition: position,
      head: folderName == null
          ? null
          : FavoriteMenuHead(
              prefix: '收藏夹 ',
              emphasis: folderName,
              suffix: '${folderCount == null ? '' : ' · $folderCount 本'}'
                  '${currentGroupName == null ? '' : ' · $currentGroupName'}',
            ),
      items: [
        // 首项「多选」：点一下就直接进多选且该夹已选中，省掉"长按再点一次"。
        if (allowMultiSelect)
          const FavoriteMenuItemSpec(
            value: FolderMenuAction.multiSelect,
            icon: Icons.checklist,
            label: '多选',
          ),
        const FavoriteMenuItemSpec(
          value: FolderMenuAction.rename,
          icon: Icons.edit_outlined,
          label: '重命名',
        ),
        const FavoriteMenuItemSpec(
          value: FolderMenuAction.updateCards,
          icon: Icons.refresh,
          label: '更新卡片信息',
        ),
        if (groups.length > 1)
          FavoriteMenuItemSpec(
            value: FolderMenuAction.move,
            icon: Icons.drive_file_move_outline,
            label: '移动到分组',
            hint: '$moveTargets 个可选',
          ),
        const FavoriteMenuItemSpec(
          value: FolderMenuAction.copy,
          icon: Icons.copy_all_outlined,
          label: '复制到分组',
        ),
        const FavoriteMenuItemSpec(
          value: FolderMenuAction.delete,
          icon: Icons.delete_outline,
          label: '删除',
          danger: true,
        ),
      ],
    );
    if (!mounted) return null;
    return action;
  }

  /// 远程视图（无分组的旧抽屉）的夹菜单：弹出后立刻执行。
  ///
  /// 远程视图没有多选，所以复用 [_showFolderMenu] 时关掉「多选」项
  /// （[FolderMenuAction.multiSelect] 在那里既不该出现、也没人接）。
  Future<void> _showRemoteFolderMenu(String folder, Offset position) async {
    final action = await _showFolderMenu(
      position,
      allowMultiSelect: false,
      folderName: folder,
      folderCount: _folderCounts[folder] ?? 0,
    );
    if (!mounted || action == null) return;
    await _runFolderMenuAction(action, folder);
  }

  /// 执行菜单里除「多选」以外的动作（「多选」由 pager 自己处理，见
  /// [_showFolderMenu]）。
  Future<void> _runFolderMenuAction(
    FolderMenuAction action,
    String folder,
  ) async {
    if (!mounted) return;
    final snapshot = _snapshot;
    final groupId = snapshot?.groupIdOfFolder(folder) ?? _selectedGroupId;
    switch (action) {
      case FolderMenuAction.multiSelect:
        // 不会到这里：pager 自己接住了这一项。
        return;
      case FolderMenuAction.rename:
        await _renameFolder(folder);
        return;
      case FolderMenuAction.updateCards:
        await _updateCardInfoFor(folder);
        return;
      // 「移动到分组 / 复制到分组」**不会到这里**了：它们已由 pager 接管，
      // 改成在分组栏**就地选目标**（呼吸 → 点组 → 确定），不再弹
      // `showFavoriteGroupTargetPicker` 底部选择器。这两支保留为防御性分支
      // （远程视图的菜单不含这两项，见 `_showRemoteFolderMenu`），真到了这里
      // 就退回旧的选择器路径，行为仍然正确。
      case FolderMenuAction.move:
        await _moveFolders([folder], fromGroupId: groupId);
        return;
      case FolderMenuAction.copy:
        await _copyFolders([folder]);
        return;
      case FolderMenuAction.delete:
        if (_isRemoteView) {
          await _deleteFolder(folder);
        } else {
          await _deleteFolders([folder]);
        }
        return;
    }
  }

  /// 夹内列表开始滚动（124 §124.10 F1）：立即暂停自动更新队列，不再开始下一条。
  ///
  /// 当前在跑的那条自然结束（结果照常记录）；它若成功，[_runAutoUpdateAndRefresh]
  /// 会因 [_comicsScrolling] 只挂 [_pendingAutoUpdateRefresh]，不立刻 `setState`。
  void _handleComicsScrollStarted() {
    _autoUpdateScrollResumeTimer?.cancel();
    _autoUpdateScrollResumeTimer = null;
    if (_comicsScrolling) return;
    _comicsScrolling = true;
    _autoUpdateQueue.pause();
  }

  /// 收到 `ScrollEndNotification`：防抖 ~300ms 后再真正「滚停」。
  ///
  /// 为什么不直接恢复：连续 fling 时 `ScrollEnd` 与下一次 `ScrollStart` 可能只隔
  /// 几十毫秒；这里只重置计时器，期间再来 ScrollStart 会取消它（继续暂停）。
  void _handleComicsScrollEnded() {
    _autoUpdateScrollResumeTimer?.cancel();
    _autoUpdateScrollResumeTimer = Timer(_autoUpdateScrollResumeDelay, () {
      _autoUpdateScrollResumeTimer = null;
      if (!mounted) return;
      _settleComicsScroll();
    });
  }

  /// 滚停防抖结束：恢复队列，并把滚动期间挂起的刷新一次性补上。
  void _settleComicsScroll() {
    _autoUpdateScrollResumeTimer?.cancel();
    _autoUpdateScrollResumeTimer = null;
    final wasScrolling = _comicsScrolling;
    _comicsScrolling = false;
    if (wasScrolling) _autoUpdateQueue.resume();
    if (_pendingAutoUpdateRefresh) {
      _pendingAutoUpdateRefresh = false;
      if (mounted) setState(() => _contentVersion++);
    }
  }

  /// 滚动协调器卸载（切夹 / 退夹 / 进网络源 / 页面销毁）：
  /// 上一条列表的滚动状态不属于新内容 —— 取消计时、恢复队列、丢弃挂起刷新。
  ///
  /// 由 [_ComicsScrollAutoUpdateScope.dispose] 调用（卸载兜底，不依赖每个切夹
  /// 入口各自记得清理）；页面销毁时队列紧接着会被 `dispose` 掉。
  void _handleComicsScrollScopeDisposed() {
    _autoUpdateScrollResumeTimer?.cancel();
    _autoUpdateScrollResumeTimer = null;
    final wasScrolling = _comicsScrolling;
    _comicsScrolling = false;
    _pendingAutoUpdateRefresh = false;
    if (wasScrolling) _autoUpdateQueue.resume();
  }

  /// 收藏页搜索入口（124 §124.3）：**只保留顶栏放大镜 / 操作区「搜索」**，
  /// 不在夹内顶栏另加搜索按钮（§124.10 F2 按用户反馈删掉了多出来的那个）。
  ///
  /// 范围按「是否进夹」自动切换：进夹 → `favoriteFolder: _currentFolder` 只搜
  /// 当前夹；未进夹 → null，顶部全局搜索仍搜全部本地收藏。
  void _openFavoritesSearch() {
    final folder = _currentFolder;
    Navigator.of(context)
        .push(
      MaterialPageRoute(
        builder: (_) => LocalSearchPage(
          searchType: LocalSearchType.favoritesOnly,
          // 收藏夹展开时只搜当前夹（124 §124.3）；未进夹时 folder 为 null，
          // 顶部全局搜索仍搜全部收藏。
          favoriteFolder: folder,
        ),
      ),
    )
        .then((_) {
      if (mounted) _loadFolders();
    });
  }

  /// 顶栏「排序」：夹内列表的展示排序（124 §124.1）。
  ///
  /// 全局一个偏好（不按夹记）、7 项单选；选中即生效并写 prefs。排序只改展示
  /// 顺序，不写库、不改 `display_order`；`ComicsPageView` 按 `_favoritesSort`
  /// 派生展示列表，默认即收藏夹原顺序。
  Future<void> _pickFavoritesSort() async {
    final picked =
        await showLocalFavoritesSortSheet(context, current: _favoritesSort);
    if (picked == null || !mounted || picked == _favoritesSort) return;
    setState(() => _favoritesSort = picked);
    await saveLocalFavoritesSort(picked);
  }

  /// 创建自动更新队列，并把「成功后刷新夹内列表」接上（124 §124.2）。
  ///
  /// - 测试注入 [MainFavoritesPage.debugAutoUpdateRunner] 时用它；
  /// - 测试环境未注入时**整队列关闭**：既有 widget 测试进入夹后封面解析不到就
  ///   会触发，不关闭会真的走网络；
  /// - 生产用 [defaultLocalFavoriteAutoUpdateRunner]（真实更新链路）。
  LocalFavoritesAutoUpdateQueue _createAutoUpdateQueue() {
    final injected = MainFavoritesPage.debugAutoUpdateRunner;
    if (injected != null) {
      return LocalFavoritesAutoUpdateQueue(
        runner: (folder, comic) =>
            _runAutoUpdateAndRefresh(injected, folder, comic),
      );
    }
    if (_runningUnderFlutterTest) {
      return LocalFavoritesAutoUpdateQueue(enabledReader: () async => false);
    }
    return LocalFavoritesAutoUpdateQueue(
      runner: (folder, comic) => _runAutoUpdateAndRefresh(
        defaultLocalFavoriteAutoUpdateRunner,
        folder,
        comic,
      ),
    );
  }

  /// 是否运行在 `flutter test` 进程里。
  ///
  /// ⚠️ 必须读**运行期环境变量** `FLUTTER_TEST`：`flutter test` 会设置它，而
  /// `const bool.fromEnvironment('FLUTTER_TEST')` 实测是 `false`（2026-12-26），
  /// 用错会让既有 widget 测试进入夹后真的走自动更新 → 网络请求挂住整批测试。
  /// 这里只用于「未注入 runner 时默认不启用」这一层测试兜底，生产不触发。
  static bool get _runningUnderFlutterTest {
    try {
      return Platform.environment['FLUTTER_TEST']?.toLowerCase() == 'true';
    } catch (_) {
      return false;
    }
  }

  /// 跑一次自动更新；成功且仍停在当前夹时刷新夹内列表数据。
  ///
  /// 这里**不走** `_applyFolders`：它会 clear 多选并重置抽屉态，而自动更新是
  /// 静默的后台动作，不能把用户正在进行的多选清掉。`_contentVersion++` 让
  /// `ComicsPageView` 重读库（新封面/标签/作者出现），滚动位置由 controller 保留。
  Future<LocalFavoriteUpdateReport> _runAutoUpdateAndRefresh(
    LocalFavoriteAutoUpdateRunner runner,
    String folder,
    FavoriteItem comic,
  ) async {
    final report = await runner(folder, comic);
    final succeeded = report.failed == 0 &&
        !report.cancelled &&
        (report.updated > 0 || report.unchanged > 0);
    if (succeeded) {
      // 124 §124.16：收藏自动更新信息成功 → 匹配队列里同一收藏的待匹配行同步
      // 「已匹配」。真实链路已在 `updateLocalFavoritesCardInfo` 内标过（幂等，
      // 这里第二次是 0 行）；再调一次让注入 runner / 旧实现也走同一口径。
      // 槽内任何失败都只记日志 / 吞掉，不影响下面的列表刷新。
      await syncVeneraMatchAfterFavoriteInfoUpdate(
        folder: folder,
        comic: comic,
        detailSourceKey: favoriteSourceKeyForType(comic.type.key),
        updated: report.updated > 0,
      );
    }
    if (succeeded && mounted && folder == _currentFolder) {
      if (_comicsScrolling) {
        // 滚动中不重建列表（124 §124.10 F1）：列表 `setState` 会和滚动帧抢
        // 主线程（真机反馈「卡手」）。只记 pending，滚停防抖结束后由
        // [_settleComicsScroll] 统一 `_contentVersion++`，一次刷新覆盖多条成功。
        _pendingAutoUpdateRefresh = true;
      } else {
        setState(() => _contentVersion++);
      }
    }
    return report;
  }

  /// 自动更新的两条触发路径（封面解析不到 / 点击）共用：只入队，不 await、
  /// 不提示。开关、是否需要、去重、冷却都在队列内判定（124 §124.2）。
  void _autoUpdateFavorite(FavoriteItem comic) {
    final folder = _currentFolder;
    if (folder == null || _isRemoteView) return;
    unawaited(_autoUpdateQueue.enqueue(folder, comic));
  }

  Future<void> _selectLibraryView() async {
    final entries = <LibraryViewSelectorEntry<FavoritesView>>[
      for (final view in FavoritesView.values)
        LibraryViewSelectorEntry(
          value: view,
          label: _favoritesViewLabel(view),
          icon: _favoritesViewIcon(view),
        ),
    ];
    final picked = await showLibraryViewSelector<FavoritesView>(
      context: context,
      anchorContext: _viewSelectorKey.currentContext,
      title: '收藏 · 档位',
      entries: entries,
      selected: _view,
      // 本页只有「本地 / 远程」两项（2 个字 + 32 图标块 + 20 勾位），共享默认宽
      // 280 会空出近一半；上一轮固定 220 仍被用户嫌宽。改为按标题/标签的**实测
      // 像素宽**算，夹在 170–200（见 `libraryViewSelectorCompactPanelWidth`）：
      // 不写死是为了跟随应用内字号设置与语言切换——写死小值会在调大字号时挤坏
      // 文字，写死大值又会在默认字号下继续空一大片。
      panelWidth: libraryViewSelectorCompactPanelWidth(
        context: context,
        title: '收藏 · 档位',
        labels: <String>[for (final entry in entries) entry.label],
      ),
    );
    if (!mounted || picked == null || picked == _view) return;
    await _setView(picked);
  }

  /// 组内夹排序：只排**当前组**的夹，保存走组服务。
  Future<void> _openFolderReorderPage(String groupId) async {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    final names = [
      for (final folder in snapshot.foldersOf(groupId)) folder.folderName,
    ];
    if (names.isEmpty) {
      showFavoriteGroupMessage(context, '这个分组还没有收藏夹可以排序');
      return;
    }
    final ordered = await Navigator.of(context).push<List<String>>(
      MaterialPageRoute(
        builder: (_) => _FoldersReorderPage(title: '收藏夹排序', folders: names),
      ),
    );
    if (ordered == null || !mounted) return;
    final ok = await _runGroupOperation(
      () => FavoriteGroupUiBridge.reorderFolders(groupId, ordered),
      failureLabel: '收藏夹排序保存失败',
    );
    if (ok && mounted) showFavoriteGroupMessage(context, '收藏夹顺序已保存');
  }

  /// 操作区「排序」：排**当前选中分组**里的收藏夹。
  ///
  /// 分组排序已改由分组页签长按菜单触发（`_GroupManageAction.reorderGroups`），
  /// 所以操作区这个入口只负责收藏夹排序。空组的情况由
  /// [_openFolderReorderPage] 自己提示，这里只兜「还没有任何分组」。
  Future<void> _reorderFoldersInSelectedGroup() async {
    final groupId = _selectedGroupId;
    if (groupId == null) {
      showFavoriteGroupMessage(context, '还没有可排序的分组');
      return;
    }
    await _openFolderReorderPage(groupId);
  }

  /// 「更新卡片信息」入口（操作区）。
  ///
  /// 操作区在文件夹列表页（`_currentFolder == null`），所以这里先让用户选收藏夹
  /// （**可多选**，一次更新多个）；已在夹子内时则直接更新它。真正干活的是
  /// [_updateCardInfoForFolders]，文件夹卡片菜单也走同一个方法。
  Future<void> _updateCardInfo() async {
    final current = _currentFolder;
    if (current != null) {
      await _updateCardInfoFor(current);
      return;
    }
    final folders = await _pickFoldersForUpdate();
    if (folders == null || folders.isEmpty || !mounted) return;
    await _updateCardInfoForFolders(folders);
  }

  /// 选要更新卡片信息的收藏夹（**可多选**，操作区触发时用）。
  ///
  /// 面板**复用「复制到收藏夹」的同一个底部面板**（`showLocalFolderCopySheet`）：
  /// 手把 / 标题 / 分组栏 / 可滚列表 / 常驻底栏是同一套渲染，语义差别只有
  /// `selectionOnly` —— 这里只挑目标、不写库，写入时机由更新流程自己决定
  /// （逐个夹开进度框）。多选是因为用户常常要一次更新多个夹的卡片信息，
  /// 逐个夹确认太碎。
  ///
  /// 候选来自**组快照**：本地视图里沿用分组栏按组浏览；组快照还没就绪时退回
  /// 旧版夹名平铺（不能把"分组暂不可用"当成空库）。远程视图没有本地分组/夹，
  /// 保持原行为：提示「还没有收藏夹」。
  Future<List<String>?> _pickFoldersForUpdate() async {
    if (_isRemoteView) {
      showFavoriteGroupMessage(context, '还没有收藏夹');
      return null;
    }
    final snapshot = _snapshot;
    final groups = <LocalFolderTargetGroup>[
      if (snapshot != null)
        for (final group in snapshot.groups)
          LocalFolderTargetGroup(id: group.groupId, label: group.displayName),
    ];
    final folders = <LocalFolderTargetFolder>[
      if (snapshot != null)
        for (final folder in snapshot.folders)
          LocalFolderTargetFolder(
            folderName: folder.folderName,
            groupId: folder.groupId,
            count: folder.count,
          )
      else
        for (final name in _folders)
          LocalFolderTargetFolder(
            // 快照未就绪时没有归属组：groupId 字段只用于分栏，空串等价于平铺。
            folderName: name,
            groupId: '',
            count: _folderCounts[name] ?? 0,
          ),
    ];
    if (folders.isEmpty) {
      showFavoriteGroupMessage(context, '还没有收藏夹');
      return null;
    }
    // 开关默认开、全局 prefs（124 §124.2 / §124.10 F3）。这里读初始值交给
    // **标题行右侧**的开关组件；点选后由组件自己持久化，后续滚动/点击触发的
    // 队列会立即按新值判断。开关不再放弹窗底部（footer 不传）。
    final autoUpdateEnabled = await loadLocalFavoriteAutoUpdateEnabled();
    if (!mounted) return null;
    final outcome = await showLocalFolderCopySheet(
      context,
      multiSelect: true,
      selectionOnly: true,
      title: '更新卡片信息',
      hint: '勾选要更新卡片信息的收藏夹（可多选）',
      confirmLabelBuilder: (count) => '更新选中的 $count 个',
      targetGroups: groups,
      targetFolders: folders,
      // 标题行右侧：`自动更新信息 [开关] ⓘ`（默认开）；说明收进 ⓘ 浮窗。
      titleTrailing: _FavoriteAutoUpdateSwitch(initialValue: autoUpdateEnabled),
    );
    if (outcome == null || !mounted) return null;
    return outcome.targets;
  }

  /// 对**一个**收藏夹逐条拉取来源详情并回写本地库。
  Future<void> _updateCardInfoFor(String folder) =>
      _updateCardInfoForFolders(<String>[folder]);

  /// 对多个收藏夹**按顺序**逐个更新，最后只弹**一条**汇总提示。
  ///
  /// 为什么逐个夹弹进度框而不是一个框跑全部：进度分母与取消状态在
  /// `LocalFavoriteUpdateDialog` 内部（一次只能跑一个夹，且该组件要求保持不动），
  /// 串行也避免并发网络请求 + 写库。用户在某个进度框里点取消 ⇒ **停止后续夹**，
  /// 剩下没跑的记作未处理 —— 点取消的意图是"别再继续了"，不是"跳过这个夹继续下一个"。
  ///
  /// 汇总口径见 [buildLocalFolderBatchUpdateSummary]；单夹仍用
  /// [buildLocalFavoriteUpdateSummary]，文案与改版前一致。
  Future<void> _updateCardInfoForFolders(List<String> folders) async {
    if (folders.isEmpty) return;
    final reports = <LocalFavoriteUpdateReport>[];
    var unprocessed = 0;
    for (var i = 0; i < folders.length; i++) {
      final report = await showDialog<LocalFavoriteUpdateReport>(
        context: context,
        barrierDismissible: false,
        builder: (_) => PopScope(
          canPop: false,
          child: LocalFavoriteUpdateDialog(folder: folders[i]),
        ),
      );
      if (!mounted) return;
      if (report == null) {
        // `canPop: false` + 不可点遮罩下实际到不了这里；防御性地把剩余夹记作
        // 未处理，绝不假装更新过。
        unprocessed += folders.length - i;
        break;
      }
      reports.add(report);
      if (report.cancelled) {
        unprocessed += folders.length - i - 1;
        break;
      }
    }
    if (!mounted) return;
    if (reports.isNotEmpty) {
      final message = folders.length == 1
          ? buildLocalFavoriteUpdateSummary(reports.single)
          : buildLocalFolderBatchUpdateSummary(
              reports,
              unprocessedFolders: unprocessed,
            );
      showOperationFeedback(context, message.tl,
          kind: OperationFeedbackKind.localFavorite,
          status: reports.any((report) => report.failed > 0)
              ? OperationFeedbackStatus.failed
              : OperationFeedbackStatus.success);
    }
    // 兜底刷新：批量流程也会经文件夹流通知一次，这里保证界面一定拿到新值。
    unawaited(_loadFolders());
  }

  Widget _buildTopBar(BuildContext context) {
    final iconColor = Theme.of(context).colorScheme.primary;
    final networkSource = _selectedNetworkSource;
    // 本地视图恒展开：顶栏只显示当前组名（组页就是这一页的标题），不再显示
    // 「未选择」这种"还没挑点什么"的措辞。
    final currentGroup =
        _isRemoteView ? null : _snapshot?.groupById(_selectedGroupId);
    // 夹内容页的"在哪个分组的哪个夹"。
    //
    // 组名优先取 `_currentFolderGroupId`（进夹那一刻记下的归属组）而不是
    // `_selectedGroupId`：进夹后二者通常一致，但如果用户在夹页期间组快照变动、
    // 或从搜索结果直接进夹，前者的语义才是"这个夹属于谁"，不会指错组。
    final folderGroupName = _currentFolder == null
        ? null
        : (_snapshot
                ?.groupById(_currentFolderGroupId ?? _selectedGroupId)
                ?.displayName ??
            currentGroup?.displayName);
    final folderName = _currentFolder;
    final displayName = networkSource != null
        ? networkSource.favoriteData!.title
        // 夹内容页：一次给全「分组-收藏夹」（用户原话「直接就 分组-收藏夹」），
        // 不再需要单独一条面包屑。组名拿不到时**只显示夹名**，绝不出现
        // 以分隔符开头的 `-BA收藏本`。
        : (folderName != null
            ? (folderGroupName == null || folderGroupName.isEmpty
                ? folderName
                : '$folderGroupName-$folderName')
            : (currentGroup?.displayName ?? '未选择'.tl));

    return Material(
      elevation: 1,
      child: InkWell(
        hoverColor: Colors.transparent,
        // 顶栏点击按当前层级收起：网络收藏回到来源列表，夹内容页回到夹列表，
        // 远程库切换抽屉；本地组页没有第二态，因此不挂空动作。
        //
        // 在夹内容页（`_currentFolder != null`）：点这行收起、回到夹列表。
        //    ⚠️ 删掉面包屑之后，**这里就是唯一的"收起回列表"入口** —— 别再删掉
        //    这个 onTap，否则进夹后无法回到夹列表（系统返回可以，但那是两层语义）。
        //    走 [_exitFolderToRoot]。注意**不能**照抄历史版的 `_hasAnyItems` 判据：
        //    那一版抽屉可见性直接看 `_foldersExpanded`，而本轮本地视图恒展开
        //    （见 `_drawerVisible`），照抄会点了没反应；
        onTap: networkSource != null
            ? _exitNetworkSource
            : _currentFolder != null
                ? _exitFolderToRoot
                : (_isRemoteView && _hasAnyItems ? _toggleFolders : null),
        child: SizedBox(
          // 这个 key 原来挂在**面包屑**上（测试用它做"当前在夹页 / 点它回夹列表"
          // 的锚点：`local_favorites_scroll_retention_test.dart`、
          // `local_favorite_groups_ui_test.dart`）。面包屑已按用户要求删除。
          //
          // ⚠️ **只在夹内容页挂**（不是恒挂）：这个 key 的语义是"我在夹里，点我
          // 回列表"，测试用它做 `until(hitTestable())` 等待"真的进夹了"。若恒挂，
          // 顶栏在组页也存在 ⇒ 等待条件**在进夹前就满足**，用例会立刻往下走去
          // 点它（此时 `onTap` 还是 null，点了等于没点），随后永远等不到夹内容。
          // 这是 217 那条红用例的根因，别把 `_currentFolder != null` 这个条件去掉。
          key: _currentFolder == null
              ? null
              : const ValueKey<String>('favorite-group-folder-breadcrumb'),
          height: _kSecondaryTopBarHeight,
          child: Row(
            children: [
              Icon(
                networkSource != null
                    ? Icons.cloud
                    : (_currentFolder == null
                        ? Icons.folder_outlined
                        : Icons.folder),
                color: iconColor,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 16),
                ),
              ),
              if (!_isRemoteView && folderName != null) ...[
                // 124 §124.10 F2：**这里不再放搜索按钮** —— 用户要的是顶栏搜索
                // 按「是否进夹」自动切范围（见 `_openFavoritesSearch`），不是
                // 在「排序」旁再多一个入口。
                // 排序（124 §124.1）：标题行右侧、下拉箭头左边。点开 7 项底部
                // 单选表；全局一个偏好、选完即生效并持久化；只改展示顺序。
                TextButton.icon(
                  key: const ValueKey('favorite-folder-sort-button'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: _pickFavoritesSort,
                  icon: const Icon(Icons.sort, size: 18),
                  label: Text('排序'.tl),
                ),
              ],
              const SizedBox(width: 8),
              // 箭头只在**真的能收起**时给：网络来源页、夹内容页，或能切换
              // 抽屉的远程视图。本地组页恒展开，画一个点不动的箭头会误导。
              if (networkSource != null ||
                  _currentFolder != null ||
                  (_isRemoteView && _hasAnyItems))
                Icon(
                  _foldersExpanded
                      ? Icons.keyboard_arrow_up
                      : Icons.keyboard_arrow_down,
                ),
            ],
          ).paddingHorizontal(16),
        ),
      ),
    );
  }

  Widget _buildFoldersDrawer(BuildContext context, double height) {
    final networkSources = ComicSourceSettings.fromSettings(appdata.settings)
        .orderPages(
            'favorites',
            ComicSource.listedSources.where((s) => s.favoriteData != null),
            (source) => source.key);

    // ── 展开态（81 号计划）────────────────────────────────────────────────
    //
    // 用户原话："选项一，然后点击下面的本地收藏夹分组也可以恢复相当于点击按钮。
    // 也就说就是展开与折叠咯"；2026-12-08 追加更正："我说的是**展开后这块挪到下面**"
    // —— 展开 = 网络源区**变高**，把它**下面的内容整块往下推**，不是把下面删掉。
    //
    // ## 第一版做错的地方（留作教训）
    //
    // 第一版用三元表达式让展开态只保留「网络标题 + 源列表」，操作区 / chip 行 /
    // 夹网格整段不构建 —— 于是点一下"下面全没了"，用户评价「点了直接就没了」。
    // 那既不是"挪到下面"，也滑不回去。
    //
    // ## 正确形态
    //
    // **sliver 序列始终完整**（网络区 → 操作区 → chip 行 → 夹网格），只在展开态
    // 把网络区的高度从"内容高度"撑到"可用高度 `height`"，下面三段自然被推下去。
    // 用户要的"不给滚到下面去"靠**外层不滚**实现（`NeverScrollableScrollPhysics`
    // + 网络区自己 `Expanded` 内滚），而不是靠删内容。
    //
    // 高度**不另造一套**：撑满用的是抽屉自己的可用高度 `height`，它由外层
    // `LayoutBuilder` 按 `_kSecondaryTopBarHeight` 从整页高度扣出来（与收藏夹
    // 网格段争的是同一段高度）。
    final expanded = _networkSourcesExpanded && !_isRemoteView && networkSources.isNotEmpty;

    return Material(
      elevation: 1,
      child: SizedBox(
        height: height,
        width: double.infinity,
        child: DesktopScrollbarDragBehavior(
          child: Scrollbar(
            controller: _foldersScrollController,
            interactive: !expanded,
            child: CustomScrollView(
              controller: _foldersScrollController,
              // 展开态用 `NeverScrollable`：网络区已经撑满 `height`，下面三段在
              // 视口外；此时外层再可滚，用户就能把下面拉上来（用户明确不要），
              // 而且会和长按拖动争同一根手指。
              physics:
                  expanded ? const NeverScrollableScrollPhysics() : null,
              slivers: [
                if (networkSources.isEmpty)
                  const SliverToBoxAdapter(child: SizedBox(height: _kFoldersDrawerTopGap)),
                if (networkSources.isNotEmpty) ...[
                  SliverToBoxAdapter(
                    child: _dragRegion('pull', Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const SizedBox(height: _kFoldersDrawerTopGap),
                        SizedBox(
                          height: _kNetworkSourcesHeaderHeight,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 20),
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: Text('网络'.tl, style: Theme.of(context).textTheme.labelMedium),
                            ),
                          ),
                        ),
                        _NetworkSourcesSection(
                          expanded: expanded,
                          progress: _isRemoteView ? const AlwaysStoppedAnimation(0.0) : _panel,
                          dragging: _dragOrigin != null,
                          sources: networkSources,
                          flashToken: _networkSourcesFlashToken,
                          expandedHeight: height - _kNetworkSourcesExpandedReserved,
                          onReorder: (keys) => unawaited(_saveNetworkSourceOrder(keys)),
                          onTapSource: _openNetworkSource,
                          onTravel: (travel) => _panelTravel = travel,
                        ),
                      ],
                    )),
                  ),
                        const SliverToBoxAdapter(child: Divider(height: 1)),
                        const SliverToBoxAdapter(child: SizedBox(height: 8)),
                      ],

                // ── 本地/远程工具栏：档位紧跟更新信息 ─────────────────────
                SliverToBoxAdapter(
                  child: _dragRegion('push', Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: FavoritesActionRow(
                      actions: [
                        if (!_isRemoteView) ...[
                          FavoritesActionItem(
                            icon: expanded ? Icons.keyboard_arrow_up : Icons.create_new_folder_outlined,
                            label: expanded ? '收起'.tl : '新建'.tl,
                            onTap: expanded ? _toggleNetworkSources : _createFolder,
                          ),
                          FavoritesActionItem(
                            icon: Icons.search,
                            label: '搜索'.tl,
                            enabled: !expanded,
                            onTap: _openFavoritesSearch,
                          ),
                          // 「排序」在两态下语义不同：
                          // - 收起态：排**当前分组**的收藏夹（78 号二十九章口径）；
                          // - 展开态：不跳页、不切模式，只让网络源整列**缓慢闪几下**
                          //   （2400 ms / 两个波峰），表达"这些可以直接长按拖动排序"。
                          //   用 `flash-only` 子类型，是为了让测试与读代码的人一眼
                          //   看出"这个入口此刻不是排序页入口"。
                          FavoritesActionItem.flashOnly(
                            icon: Icons.reorder,
                            label: '排序'.tl,
                            tooltip:
                                expanded ? '网络源排序'.tl : '收藏夹排序'.tl,
                            onTap: expanded
                                ? _flashNetworkSourcesOrderHint
                                : _reorderFoldersInSelectedGroup,
                          ),
                          FavoritesActionItem(
                            icon: Icons.cloud_sync_outlined,
                            // 五个条目均分后每个只有 60 dp 左右，6 个字的
                            // 「更新卡片信息」（12 dp 字号要 72 dp）会折成两行，
                            // 图标与同排其它按钮错位；收成 4 个字后单行放得下，
                            // 完整语义由 tooltip 兜底。
                            label: '更新信息'.tl,
                            tooltip: '更新卡片信息'.tl,
                            enabled: !expanded,
                            onTap: _updateCardInfo,
                          ),
                        ] else ...[
                          FavoritesActionItem(
                            icon: Icons.create_new_folder_outlined,
                            label: '新建'.tl,
                            onTap: _createFolder,
                          ),
                          FavoritesActionItem(
                            icon: Icons.refresh,
                            label: '重新加载'.tl,
                            onTap: _triggerManualRemoteRefresh,
                          ),
                        ],
                        FavoritesActionItem(
                          key: _viewSelectorKey,
                          icon: _favoritesViewIcon(_view),
                          label: '档位'.tl,
                          tooltip: '收藏 · 档位：${_favoritesViewLabel(_view)}',
                          enabled: !expanded,
                          onTap: _selectLibraryView,
                        ),
                      ],
                    ),
                  ), collapse: true),
                ),
                // ── 操作区与分组栏之间**不加额外间距**（229）──────────────
                //
                // 这里原有一个 `SizedBox(height: 8)`。实测（420 dp 宽、1 倍字号）
                // 操作区与分组栏之间共有三段空白：
                //
                // | 段 | dp |
                // | --- | --- |
                // | 「档位」文字底 → 操作区 item 底（`itemHeight` 内的居中留白） | 13.5 |
                // | 操作区底 → 分组栏条顶（就是这个 `SizedBox(8)`） | 8.0 |
                // | 分组栏条顶 → 页签文字顶（42 dp 内的垂直居中） | 10.5 |
                //
                // 用户要求「这个中间有空白的间距可以去除」。前两段是**多余**的
                // （合计 21.5 dp）；第三段是页签在 42 高里垂直居中的必要留白，
                // **不能动**（动了文字贴边，且「页签条高 42 dp」有断言）。
                //
                // 所以删掉这个 8 dp，并把操作区条目的高度收到内容实际需要
                // （见 `FavoritesActionRow.itemVerticalPadding`）。删完后
                // 「档位」文字底到页签文字顶从 32 dp 降到约 14 dp。

                // ── 本地视图：分组 chip 行 + 当前组的夹网格 ─────────────────
                //
                // 本地视图的四段（网络源区 → 操作按钮 → 分组 chip 行 → 夹网格）
                // 全部在这条 `CustomScrollView` 里，共用同一个滚动条；夹网格自己
                // 不再滚（见 `favorite_group_pager.dart`）。
                //
                // 条件**只判视图与网络源**：早先这里是
                // `if (!_isRemoteView && (_snapshot?.folders.isNotEmpty ?? false))`，
                // 那个 `folders.isNotEmpty` 会在空库时连分组 UI 一起藏掉，
                // 于是「空分组空态」永远看不到 —— 空库恰恰最需要它给出新建入口。
                // 选中网络源时整段退出：网络收藏是独立一片内容，不能与组页并存。
                //
                // ⚠️ 已知不完善（本轮**不改**，结构改动风险 > 收益）：这里的条件与
                // `_drawerVisible` 是**两套判据**——进夹后本段仍会被构建，只是随抽屉
                // 被 `AnimatedOpacity(opacity: 0)` + `IgnorePointer` 藏住。
                // 统一到 `_drawerVisible` 留待后续（见 `交接待办.md`）。
                if (!_isRemoteView && _selectedNetworkSource == null)
                  SliverToBoxAdapter(child: _buildGroupFlow()),
                // 加载中只让**这一块**转圈：抽屉上方的操作区（新建/搜索/排序/
                // 更新信息）与页面顶栏必须保持可用，否则远程库不响应时整页没法操作。
                if (_isRemoteView && _loading)
                  const SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.symmetric(vertical: 40),
                      child: Center(child: CircularProgressIndicator()),
                    ),
                  )
                else if (_isRemoteView && _loadIssue != null)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.cloud_off_outlined,
                              size: 56, color: Colors.grey),
                          const SizedBox(height: 12),
                          Text(_loadIssue!),
                          const SizedBox(height: 12),
                          FilledButton.icon(
                            onPressed: _triggerManualRemoteRefresh,
                            icon: const Icon(Icons.refresh),
                            label: Text('重新加载'.tl),
                          ),
                        ],
                      ),
                    ),
                  )
                else if (_isRemoteView && _folders.isEmpty)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(child: Text('这里什么都没有'.tl)),
                  )
                else if (_isRemoteView)
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
                    sliver: SliverGrid(
                      gridDelegate:
                          const SliverGridDelegateWithMaxCrossAxisExtent(
                        maxCrossAxisExtent: 320,
                        mainAxisExtent: 48,
                        mainAxisSpacing: 6,
                        crossAxisSpacing: 12,
                      ),
                      delegate: SliverChildBuilderDelegate(
                        (context, index) {
                          final folder = _folders[index];
                          return _FolderTile(
                            folder: folder,
                            count: _folderCounts[folder] ?? 0,
                            selected: folder == _currentFolder,
                            onTap: () => _openFolder(folder),
                            onMenu: (position) =>
                                _showRemoteFolderMenu(folder, position),
                          );
                        },
                        childCount: _folders.length,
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

  Widget _buildContent() {
    // 网络收藏视图优先：它是独立的一片内容，与分组无关。
    final networkSource = _selectedNetworkSource;
    if (networkSource != null) {
      return NetworkFavoriteWidget(
        key: ValueKey('network:${networkSource.key}'),
        source: networkSource,
        onExitSource: _exitNetworkSource,
      );
    }

    // 远程视图沿用旧的"抽屉列夹 + 内容区展示夹内漫画"，没有组的概念。
    if (_isRemoteView) {
      if (_loading) {
        return const Center(child: CircularProgressIndicator());
      }
      final folder = _currentFolder;
      if (folder == null) {
        return Center(
          child: Text(_folders.isEmpty ? '这里什么都没有'.tl : '选择收藏夹'.tl),
        );
      }
      return _RemoteFavoritesComicsPageView(
        key: ValueKey('remote:$folder:$_contentVersion'),
        folder: folder,
        items: _remoteFolderItems[folder] ?? const <RemoteFavoriteItem>[],
        client: _remoteClient,
        onDelete: (item) async {
          await _remoteClient?.deleteRemoteFavorite(folder, item);
          await _loadFolders(preferredFolder: folder);
        },
      );
    }

    // ── 本地视图：组 → 夹 → 漫画 ────────────────────────────────────────────
    final folder = _currentFolder;
    if (folder != null) {
      // 不再套 `Column` + 面包屑：用户要求删掉那条面包屑，"在哪个分组"的信息
      // 已经并进顶栏（`分组-收藏夹`，见 `_buildTopBar`）。这里直接铺内容区。
      // 124 §124.10 F1：包一层滚动协调器 —— 滚动中暂停自动更新队列、成功的
      // 刷新挂到滚停后；协调器按夹名 Key，卸载（切夹 / 退夹）即恢复并丢弃挂起。
      return _ComicsScrollAutoUpdateScope(
        key: ValueKey(('comics-scroll-auto-update', folder)),
        onScrollStarted: _handleComicsScrollStarted,
        onScrollEnded: _handleComicsScrollEnded,
        onDisposed: _handleComicsScrollScopeDisposed,
        child: ComicsPageView(
          // 内容版本只刷新数据；放进 Key 会销毁同收藏夹的 ScrollController。
          // 夹身份稳定，所以按夹名做 Key（切夹才换控制器）。
          key: ValueKey(('local-favorites', folder)),
          folder: folder,
          refreshVersion: _contentVersion,
          selectedComics: _selectedComics,
          // 返回键在"夹内漫画多选"时先退多选（本页 PopScope 经它下发）。
          selectionController: _comicSelection,
          // 排序（124 §124.1）：全局偏好只决定展示顺序，不写库。
          sort: _favoritesSort,
          // 自动更新（124 §124.2 / §124.22）：封面解析不到 / 点击都交给后台串行队列。
          onComicVisible: _autoUpdateFavorite,
          onComicTapped: _autoUpdateFavorite,
        ),
      );
    }

    // ── 本地组页：分组 UI 已经搬进抽屉那条滚动流（`_buildGroupFlow`）──
    //
    // 内容区**不能再渲染第二个 `FavoriteGroupPager`**：抽屉里的那条不是浮层
    // 替代品，而是唯一实例，两层同时画会出现两条 chip 行。因为抽屉 `Material`
    // 不透明且与内容区几何完全重合，这里的 pager 只会被盖住、又被
    // `find.byType(...).evaluate().isNotEmpty` 当成"另一个入口"。
    return const SizedBox.shrink();
  }

  /// 分组段可用的**视口高度**（屏高减去本区域顶部已占用的高度）。
  ///
  /// 为什么需要它：`_buildGroupFlow` 挂在 `SliverToBoxAdapter` 里，
  /// `constraints.maxHeight` 实测是 `Infinity`（主轴无界），拿不到"还剩多高"。
  /// 而内容少时又必须让这段**至少撑满一屏**，否则页签下方的 `PageView` 视口
  /// 只有内容那么高，横滑切组的手势区域跟着缩水（用户真机反馈）。
  ///
  /// 取法：`屏高 − 本区域顶部的全局 y`。
  /// - 顶部 y 用锚点 `RenderBox.localToGlobal` 实测（[_groupFlowAnchorKey]），
  ///   顶栏 / 操作区 / 网络源区 / 状态栏等"上方占用"全部自动算进去，不需要
  ///   手工累加（手工累加一旦上方新增一行就失准）；
  /// - 首帧锚点还没布局好（拿不到 box / 没 size）时退化为"按内容高度"，
  ///   即返回 0，效果与改动前完全一致（不会因为量不到而把页面撑高）。
  ///
  /// 这个区域是滚动流最后一段，下面没有常驻内容，所以"撑满到屏底"是对的。
  double _availableFlowHeight(BuildContext context) {
    final box = _groupFlowAnchorKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return 0;
    final top = box.localToGlobal(Offset.zero).dy;
    if (!top.isFinite) return 0;
    final screen = MediaQuery.sizeOf(context).height;
    // 留 0：这段就是滚动流末尾，撑到屏底即可（超出由整页滚动消化）。
    final available = screen - top;
    return available > 0 ? available : 0;
  }

  /// 抽屉滚动流里的分组段：分组 chip 行 + 当前组的夹网格。
  ///
  /// ## 为什么必须显式给高度
  ///
  /// `FavoriteGroupPager` 内部有两处 `Expanded`（多选栏下的 `PageView`、
  /// 顶层 chip 行下的 body），放进 `SliverToBoxAdapter` 会因高度无界直接抛错。
  /// 高度按**同一个列数算式**算出来，与夹网格真实排版一致：
  ///
  /// - `C = (maxWidth / 340).ceil().clamp(1, 4)`：夹卡片 320 dp 封顶，与
  ///   `favorite_group_pager.dart` 的 `_buildSectionGrid` 同一算式，不要另立一套；
  /// - `R = (folderCount / C).ceil()`：当前组的行数；
  /// - 网格高 = 上 8 + R 行高 + (R-1) 行间 8 + 下 16（padding/间距与网格一致）。
  ///
  /// **不设 `shrinkWrap` 阈值**：夹多时页面就长、跟着整页滚，pager 内部不滚。
  /// 首帧若实测明显变卡，下一步是把 `_buildSectionGrid` 换成直连外层
  /// `CustomScrollView` 的 `SliverGrid`（属优化，不在本轮）。
  Widget _buildGroupFlow() {
    // 组数据未就绪时与内容区原逻辑一致：只让这一块转圈。
    if (_groupLoading || (_groupsSnapshot == null && _groupIssue == null)) {
      return const SizedBox(
        height: _kGroupFlowLoadingHeight,
        child: Center(child: CircularProgressIndicator()),
      );
    }
    final sections = _groupSections();
    // 当前组的夹数量：必须与 pager 内部 `_buildSectionGrid` 实际画的那一组一致，
    // 否则高度会算成另一组（少算->网格被裁，多算->底部空白）。
    //
    // pager 的 `_indexOf(selectedGroupId)` 在选中组失效时回落到**第 0 个
    // section**，所以这里也按 sections 取，不要改成"回落到默认组"：
    // 回落到默认组时若默认组夹数更少，高度会不足、网格被 `Expanded` 裁掉。
    final selectedIndex = sections.indexWhere(
      (section) => section.groupId == _selectedGroupId,
    );
    final folderCount = sections.isEmpty
        ? 0
        : sections[selectedIndex < 0 ? 0 : selectedIndex].folders.length;
    return LayoutBuilder(
      builder: (context, constraints) {
        // 与 `favorite_group_pager.dart` L304 同一算式，不要另立一套。
        final columns = (constraints.maxWidth / 340).ceil().clamp(1, 4);
        final rows = (folderCount / columns).ceil();
        final tileHeight = FavoriteGroupFolderTile.heightFor(context);
        // 上 8 / 行间 8 / 下 16：与网格的 padding 与 mainAxisSpacing 一致。
        final gridHeight = folderCount == 0
            // 空态没有固有高度，按**当帧实测**算（换行也要算进去），200 只是下限。
            // 写死 200 时 2 倍字号下 `Column` 底部会抛 RenderFlex overflow。
            // 可用宽度要扣掉空态自己的左右 24 内边距，否则会高估单行容量、少算行数。
            ? _groupEmptyStateHeight(
                context,
                math.max(0, constraints.maxWidth - 48),
                // 全库没有别的夹时「移入收藏夹」不渲染，按钮行更矮。
                hasAnyFolderElsewhere: sections.any(
                  (section) => section.folders.isNotEmpty,
                ),
              )
            : 8 + rows * tileHeight + (rows - 1) * 8 + 16;
        // 用 `AnimatedContainer` 而不是 `SizedBox`：多选栏出现/消失时高度变化
        // 会瞬间跳变，网格跟着跳位。
        //
        // ⚠️ 曲线是 `easeOutBack` 而**不是** `easeOutCubic`：用户明确要的是
        // 「把下面区域**弹开**」——要弹性、要那一记回弹。`easeOutCubic` 只减速、
        // 不过冲，读起来是"平滑地推"，没有弹一下的感觉；`easeOutBack` 会先冲过
        // 目标值约 10% 再回落，正好是"推开 + 弹回"。改成 cubic 之前先看这条。
        //
        // 时长 240ms（不是 180）：弹性需要余量，180ms 里回弹那一段看不清。
        // 过冲期间容器比内容略高（底部露一点空白，随即回落）、消失时先缩过头再
        // 回来 —— 都是弹性的正常表现；父级是 `SliverToBoxAdapter`（高度自适应），
        // 不会因此触发 RenderFlex overflow。
        //
        // 只改**高度过渡**，不动网格内部布局；系统「减弱动画」开启时
        // `duration: Duration.zero`（与 `ComicSelectionFrame` / `GroupTabBar`
        // 同一口径，无障碍降级不能让动画强行播完）。
        // 内容需要的自然高度。
        //
        // 多选栏那份优先用 **pager 上报的真实高度**（`_selectionBarHeight`，由
        // pager 内部 `AnimatedSize` 量得），不再依赖手算。手算的
        // `_groupSelectionBarHeight` 在真机上算出 ~110 dp 而 `Wrap` 真实布局只有
        // ~52 dp，差额会变成底部留白或把网格挤掉（227 用户反馈「变高了」）。
        //
        // 首次进入多选、上报还没回来时仍用 `_groupSelectionBarHeight` 兜底：
        // 它对 1 倍字号是够接近的近似值，且只影响一帧（首个 layout 后的下一帧
        // 就会收到真实值）。兜底保留也兼顾了「pager 未上报」的旧路径。
        final contentH = FavoriteGroupTabStrip.tabHeight +
            (_groupFlowSelecting
                ? (_selectionBarHeight ??
                    _groupSelectionBarHeight(context, constraints.maxWidth))
                : 0) +
            gridHeight;
        // **至少撑满可用视口**，否则内容少时 `Expanded(PageView)` 的视口只有
        // 一小块，横滑切组的手势区域就跟着缩水（用户真机反馈：「只有有收藏夹的
        // 区域才能滑动」，没有收藏夹时"只有框选的区域"能滑）。
        //
        // ## 可用高度怎么取（为什么不是 ∞）
        //
        // 这里的 `constraints.maxHeight` **实测是 `Infinity`**（本区域挂在
        // `CustomScrollView` 的 `SliverToBoxAdapter` 里，不受主轴约束），
        // 所以不能用它。改为"屏高 − 本区域顶部的全局 y"：
        //
        // - 本区域是这条滚动流的**最后一段**，它下面没有别的常驻内容；
        // - `顶部 y` 用外层 `LayoutBuilder` 的 `RenderBox` 实测（见
        //   `_availableFlowHeight`），因此顶栏 / 操作区 / 状态栏等"上方占用"
        //   全部自动算进去，不需要手工累加那些高度（手工累加一旦上方新增一行
        //   就会失准）；
        // - 整页仍可滚：内容多时 `contentH > 可用高`，取 `contentH`，页面就变长。
        //
        // ⚠️ **不能用 `SliverFillRemaining(hasScrollBody: false)` 代替**：它先
        // 调 `getMaxIntrinsicHeight` 探固有高度，而本子树含 `LayoutBuilder`
        // （不支持固有尺寸）⇒ 直接抛
        // `RenderBox was not laid out` / intrinsic 断言（实测 302 个异常、
        // 组页签条整个消失）。这条路已经试过，别再走。
        final flowHeight = math.max(contentH, _availableFlowHeight(context));
        // ── 外层只提供**最终高度**，不做动画（226 ③ → 227）────────────────
        //
        // 视觉过渡由 `FavoriteGroupPager._buildAnimatedSelectionBar` 的
        // `AnimatedSize` 负责（高度按 `Wrap` 真实布局，从 0 高长出来）。
        // 这里必须是**固定高度的 `SizedBox`**：pager 内部有两处 `Expanded`，
        // 高度无界会直接抛错；两边同时动还会叠加成双份动画。
        //
        // 223/226 曾在这里用 `AnimatedContainer` + `Clip.hardEdge`，有两个问题：
        // ① 裁剪方向在容器**底部**，而蓝条在 pager 的 `Column` 顶部、一出现就是
        // 完整高度 ⇒ 裁不到它；② 手算高度与 `Wrap` 真实高度不符 ⇒ 蓝条变高。
        return SizedBox(
          key: _groupFlowAnchorKey,
          height: flowHeight,
          child: FavoriteGroupPager(
            // 多选栏真实高度变化时回传，供上面的 `contentH` 算式使用。
            onSelectionBarHeightChanged: _handleSelectionBarHeightChanged,
            // 参数与内容区旧调用逐项一致（15 项），只多了这一层高度约束。
            sections: sections,
            selectedGroupId: _selectedGroupId,
            onGroupSelected: _selectGroup,
            onOpenFolder: _openFolder,
            // pager 只负责"弹完接住「多选」"，其余动作回到本页执行。
            onFolderMenu: (folderName, position) => _showFolderMenu(
              position,
              folderName: folderName,
              folderCount: _snapshot?.countOf(folderName),
            ),
            onFolderMenuAction: (action, folderName) =>
                _runFolderMenuAction(action, folderName),
            onCreateFolder: _createFolderInGroup,
            onMoveFolders: (folders) =>
                folders.isEmpty ? _pickAndMoveFolders() : _moveFolders(folders),
            onCopyFolders: (folders) =>
                folders.isEmpty ? _pickAndCopyFolders() : _copyFolders(folders),
            // 就地选目标后的执行入口：目标组已由用户在分组栏选好，直接执行，
            // 不再弹 `showFavoriteGroupTargetPicker`。
            onMoveFoldersTo: (folders, targetGroupId, _) =>
                _moveFoldersTo(folders, targetGroupId),
            onCopyFoldersTo: (folders, targetGroupId, _) =>
                _copyFoldersTo(folders, targetGroupId),
            onDeleteFolders: _deleteFolders,
            // 多选栏是 pager 内部状态：它长高时外层必须一起长，否则网格
            // 被夹掉一截。这里只跟着改高度，不改任何 pager 语义。
            onEnterSelectionChanged: _handleGroupFlowSelectionChanged,
            // 返回键要退多选时，经这个控制器**命令** pager 自己清状态。
            selectionController: _groupSelection,
            // 长按组页签 → 针对该组的菜单（页签条右端的管理按钮已删除，
            // **长按是收藏页唯一的组管理入口**，见 `_showGroupMenu`）。
            onGroupLongPress: (groupId, position) =>
                _showGroupMenu(position, groupId),
            structureBusy: _groupStructureBusy,
            loading: false,
            loadIssue: _groupIssue,
            onRetry: _retryGroups,
          ),
        );
      },
    );
  }

  /// 多选栏需要的高度（取实测与下限的较大者）。
  ///
  /// pager 里的 `_buildSelectionBar` 是两层 `Wrap`：宽度够时"退出多选 + 计数"
  /// 与"移动/复制/删除"落在**同一行**（1 倍字号下栏高就是 56 dp）；放不下时
  /// 外层 `Wrap` 会把动作整组折到第二行。折行后栏会变高，而外层 `Expanded`
  /// 只能从**网格**高度里让出差额 —— 网格是 `NeverScrollableScrollPhysics`，
  /// 被裁的夹既拖不出来也够不着，是可达的无障碍缺陷。
  ///
  /// 所以这里按当帧实测算，而不是写死 [_kGroupSelectionBarHeight]：
  /// - 第一行：`IconButton` 44 dp 与"已选择 N 个收藏夹"单行文字取大者；
  /// - 动作行：每个 `TextButton.icon` 最小 44（`_SelectionAction` 已钉
  ///   `visualDensity: standard`、`minimumSize: Size(0, 44)`），2 倍字号下文字
  ///   行高更大，取 `max(44, 文字行高 + 上下内边距 8)`；
  /// - 动作按固有宽度判断占几行（宽度 = 图标 20 + 图标间距 8 + 文字宽 + 左右 8×2）；
  /// - 加上栏自身 `Padding(top: 4, bottom: 4)` 与 `runSpacing: 4`，末尾再加 8 dp 余量。
  ///
  /// 下限仍是 [_kGroupSelectionBarHeight]（56），保证低字号下不会塌。
  static double _groupSelectionBarHeight(
    BuildContext context,
    double maxWidth,
  ) {
    final theme = Theme.of(context);
    final textScaler = MediaQuery.textScalerOf(context);

    /// 按给定宽度量一段文字的高度（`maxLines: null` 允许换行）。
    double textHeightOf(TextStyle? style, String text, double width) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
        maxLines: null,
      )..layout(maxWidth: math.max(1, width));
      final height = painter.height;
      painter.dispose();
      return height;
    }

    double textWidthOf(TextStyle? style, String text) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
        maxLines: 1,
      )..layout();
      final width = painter.width;
      painter.dispose();
      return width;
    }

    // 栏自身：`Padding(only(right: 8, top: 4, bottom: 4))`。
    const verticalPadding = 4.0 + 4.0;
    final contentWidth = math.max(1.0, maxWidth - 8);

    // 第一行：退出按钮 44 + 计数文字（`Flexible` + `maxLines: 1`，不会折行）。
    final titleTextHeight =
        textHeightOf(theme.textTheme.bodyMedium, '已选择', contentWidth - 48);
    final firstRowHeight = math.max(44.0, titleTextHeight);
    final firstRowWidth = 48 +
        math.min(
          contentWidth - 48,
          textWidthOf(theme.textTheme.bodyMedium, '已选择 99 个收藏夹'),
        );

    // 动作行：每个按钮宽度 = 图标 20 + 间距 8 + 文字宽 + 左右内边距 8×2。
    final actionStyle = theme.textTheme.labelLarge;
    var rowWidth = 0.0;
    var actionRows = 1;
    var actionButtonHeight = 44.0;
    for (final label in const ['移动', '复制', '删除']) {
      final buttonWidth = 20 + 8 + textWidthOf(actionStyle, label) + 8 + 8;
      actionButtonHeight = math.max(
        actionButtonHeight,
        textHeightOf(
              actionStyle,
              label,
              math.max(1.0, contentWidth),
            ) +
            8,
      );
      if (rowWidth > 0 && rowWidth + 4 + buttonWidth > contentWidth) {
        actionRows++;
        rowWidth = buttonWidth;
      } else {
        rowWidth += (rowWidth > 0 ? 4 : 0) + buttonWidth;
      }
    }
    final actionsWidth = rowWidth;
    final actionsHeight =
        actionRows * actionButtonHeight + (actionRows - 1) * 4; // runSpacing 4

    // 外层 `Wrap`：第一行与动作组能否落在同一行。
    final wrapRows = (firstRowWidth + 4 + actionsWidth <= contentWidth) ? 1 : 2;
    final content = wrapRows == 1
        ? math.max(firstRowHeight, actionsHeight)
        : firstRowHeight + 4 + actionsHeight; // runSpacing 4

    // 余量 8：`Wrap` 的 run 高与实测行高之间可能有几 px 差。
    return math.max(
      _kGroupSelectionBarHeight,
      content + verticalPadding + 8,
    );
  }

  /// 空分组空态需要的高度（取实测与下限的较大者）。
  ///
  /// `FavoriteGroupEmptyState` 的结构是固定的（图标 56 / 两行文字 / 一行按钮），
  /// 但它**没有固有高度**（外层是 `Center` + `SingleChildScrollView`），所以
  /// 放进 `SliverToBoxAdapter` 必须由调用方给。写死一个数会在字号或宽度变化时
  /// 溢出：158c 实测 2 倍字号 + 420 dp 宽下底部溢出 52 px。
  ///
  /// 这里用 [TextPainter] 按**真实解析后的样式与真实可用宽度**量两行文字
  /// （**允许换行**：2 倍字号下副标题会折成两行，按单行量会少算一整行，
  /// 那正是 52 px 溢出的来源），再加图标、固定间隙、按钮行与
  /// `SingleChildScrollView` 的上下内边距 —— 与空态自身的内边距一致，
  /// 不靠裁切或缩字号。测量失手时下限 [minHeight] 兜底。
  ///
  /// [maxWidth] 必须是**空态内容实际可用宽度**（已扣掉左右 24 内边距）。
  static double _groupEmptyStateHeight(
    BuildContext context,
    double maxWidth, {
    required bool hasAnyFolderElsewhere,
  }) {
    final theme = Theme.of(context);
    final textScaler = MediaQuery.textScalerOf(context);

    /// 按给定宽度量一段文字，`maxLines: null` 让它在需要时换行。
    double textHeightOf(TextStyle? style, String text) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
        maxLines: null,
      )..layout(maxWidth: maxWidth);
      final height = painter.height;
      painter.dispose();
      return height;
    }

    // 与 `FavoriteGroupEmptyState` 里的文案逐字一致：两行文字 + 按钮文案。
    final titleHeight = textHeightOf(theme.textTheme.bodyLarge, '这个分组还没有收藏夹');
    final subtitleHeight =
        textHeightOf(theme.textTheme.bodySmall, '漫画不会丢：移动收藏夹只改它属于哪个组');

    // 按钮行：空态用 `Wrap`，放不下就换行。按每个按钮的固有宽度判断占几行。
    final buttonLabels = <String>[
      '新建收藏夹',
      if (hasAnyFolderElsewhere) '移入收藏夹',
    ];
    final buttonStyle = theme.textTheme.labelLarge;
    var rowWidth = 0.0;
    var buttonRows = 1;
    // 估算每个按钮：图标 24 + 图标间距 8 + 文字 + 左右内边距 24。
    for (final label in buttonLabels) {
      final labelWidth = _measureTextWidth(label, buttonStyle, textScaler);
      final buttonWidth = 24 + 8 + labelWidth + 24;
      if (rowWidth > 0 && rowWidth + 8 + buttonWidth > maxWidth) {
        buttonRows++;
        rowWidth = buttonWidth;
      } else {
        rowWidth += (rowWidth > 0 ? 8 : 0) + buttonWidth;
      }
    }
    // 每个按钮行至少 44（`FilledButton` 在 2 倍字号下会长高，用最大行高兜住）。
    final buttonRowHeight = math.max(
        _kGroupEmptyStateButtonRow, textHeightOf(buttonStyle, '新建收藏夹') + 24);
    final buttonsHeight =
        buttonRows * buttonRowHeight + (buttonRows - 1) * 8; // Wrap.runSpacing

    // 图标 56 + 三个固定间隙 + 两段文字 + 按钮行 + SingleChildScrollView 上下 16。
    const verticalPadding = 16.0 * 2;
    const iconHeight = 56.0;
    final content = iconHeight +
        _kGroupEmptyStateGaps +
        titleHeight +
        subtitleHeight +
        buttonsHeight +
        verticalPadding;
    // 余量：`TextPainter` 量的是排版高度，而 `Center` 里 `SingleChildScrollView`
    // 的 `shrinkWrap` 尺寸与实际渲染可能差几个 px（描边/字体内边距）。
    // 给 8 dp 兜底，宁可底部多一条窄空白，也不要再抛 RenderFlex overflow。
    const safetyMargin = 8.0;
    return math.max(_kGroupFlowEmptyMinHeight, content + safetyMargin);
  }

  /// 量一段文字在给定字号下的**单行**宽度（用于判断按钮是否换行）。
  static double _measureTextWidth(
    String text,
    TextStyle? style,
    TextScaler textScaler,
  ) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  /// pager 报来"进入/退出多选"。只用来给 [_buildGroupFlow] 改高度。
  ///
  /// pager 会在 `didUpdateWidget`（组顺序变了、当前组没了）里清多选，那是
  /// 构建期；此时直接 `setState` 会命中「构建期间 markNeedsBuild」。高度差
  /// 差一帧不会溢出（多出来的 56 只是让网格多一截空白，少了只是网格被裁），
  /// 所以这种情况下顺延到下一帧。
  void _handleGroupFlowSelectionChanged(bool selecting) {
    if (_groupFlowSelecting == selecting) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _groupFlowSelecting == selecting) return;
        setState(() => _groupFlowSelecting = selecting);
      });
      return;
    }
    setState(() => _groupFlowSelecting = selecting);
  }

  /// 从**夹内容页**回到该组的夹列表（面包屑与顶栏共用同一条路径）。
  ///
  /// 抽出来的原因：面包屑与顶栏都要做同一套状态清理。两份拷贝一旦漂移，
  /// 就会出现"从面包屑返回正常、点顶栏返回却留着旧选中"这种半失效交互。
  ///
  /// 清理项（缺一不可）：
  /// - `_currentFolder = null`：内容区回到组页；
  /// - `_foldersExpanded`：本地恒展开（整页滚动流），远程沿用旧语义（展开抽屉）；
  /// - `_FavoritesPageSession`：离开这一页再回来仍停在同一处；
  /// - `_selectedComics.clear()`：夹内的多选属于那个夹，不能带到组页。
  void _exitFolderToRoot() {
    setState(() {
      _currentFolder = null;
      _foldersExpanded = _isRemoteView || _drawerVisible;
      _FavoritesPageSession.currentFolder = null;
      _FavoritesPageSession.foldersExpanded = _foldersExpanded;
      _selectedComics.clear();
    });
  }

  /// 长按某个分组页签 → **针对该组**的菜单。
  ///
  /// 用户原话：「哪一个分组栏右边的按钮就不用了，直接长按分组就能出菜单并且还能
  /// 具体到某个菜单」。所以这里不再是过去的"全局分组管理"，而是"这一组能做什么"：
  /// 头部写明是哪个组、里面有几个收藏夹（`**禁漫** · 2 个收藏夹`），菜单项也
  /// 只作用于被长按的那一组。
  ///
  /// ⚠️ **长按是收藏页唯一的组管理入口**：页签条右端那个 `Icons.tune` 的
  /// 「分组管理」按钮已按用户要求删除（连同它的 tooltip）。别再把它加回来——
  /// 两个入口并存正是用户这次要消掉的东西。
  ///
  /// 外观与夹菜单**共用** `showFavoriteMenu` / `FavoriteMenuPanel`（设计稿
  /// `group-menu.html` 的 `.menu*` 规则），不另写一套：两处一旦各自漂移，
  /// 用户就会看到"同一个应用里两种菜单"。
  Future<void> _showGroupMenu(Offset position, String groupId) async {
    final snapshot = _snapshot;
    final group = snapshot?.groupById(groupId);
    // 组在长按与菜单弹出之间被删掉了：不弹一个属于"不存在的组"的菜单。
    if (group == null) return;
    final folderCount = snapshot?.foldersOf(group.groupId).length ?? 0;
    final defaultName = snapshot?.defaultGroup?.displayName ?? '默认';
    final canDelete = !group.isDefault;
    final action = await showFavoriteMenu<_GroupManageAction>(
      context: context,
      globalPosition: position,
      // 头部就是"是哪个组"：加粗组名 + 收藏夹数量。
      head: FavoriteMenuHead(
        emphasis: group.displayName,
        suffix: ' · $folderCount 个收藏夹',
      ),
      // 设计稿 `.menu__note`：把"删了会怎样"提前说清，用户才不会以为漫画被删。
      note: canDelete
          ? (folderCount == 0
              ? '这个分组没有收藏夹，删除后不可恢复'
              : '删除分组时，组里的 $folderCount 个收藏夹会移到「$defaultName」')
          : '默认分组不可删除',
      items: [
        FavoriteMenuItemSpec(
          value: _GroupManageAction.rename,
          icon: Icons.edit_outlined,
          label: group.isDefault ? '重命名默认组' : '重命名分组',
        ),
        // 组内排序只对"有夹的组"有意义：空组的排序页没有可拖的东西。
        if (folderCount > 0)
          const FavoriteMenuItemSpec(
            value: _GroupManageAction.reorderFolders,
            icon: Icons.reorder,
            label: '在组内排序收藏夹',
          ),
        const FavoriteMenuItemSpec(
          value: _GroupManageAction.reorderGroups,
          icon: Icons.swap_vert,
          label: '分组排序',
        ),
        // 建组在操作区「新建」两档弹层里也有；这里保留一份，只是为了不让
        // "在组页上顺手新建一个组"变成必须回到顶部操作区的长跳转。
        const FavoriteMenuItemSpec(
          value: _GroupManageAction.createGroup,
          icon: Icons.create_new_folder_outlined,
          label: '新建分组',
        ),
        // 默认组不给删除入口：菜单项本身按 isDefault 隐藏，执行处再兜一层。
        if (canDelete)
          const FavoriteMenuItemSpec(
            value: _GroupManageAction.delete,
            icon: Icons.delete_outline,
            label: '删除分组',
            danger: true,
          ),
      ],
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _GroupManageAction.rename:
        await _renameGroup(group.groupId);
        return;
      case _GroupManageAction.reorderFolders:
        await _openFolderReorderPage(group.groupId);
        return;
      case _GroupManageAction.reorderGroups:
        await _reorderGroups();
        return;
      case _GroupManageAction.createGroup:
        await _createGroup();
        return;
      case _GroupManageAction.delete:
        if (!group.isDefault) await _deleteGroup(group.groupId);
        return;
    }
  }

  /// 空组里点「移入收藏夹」：从全库挑夹，直接移进**当前组**。
  ///
  /// 这里不再弹目标组选择器：入口本身就是"移入当前组"，再问一次目标会把
  /// 同一个决定问两遍。选择器列出全部组的夹，所以不会漏掉别的组。
  Future<void> _pickAndMoveFolders() async {
    final snapshot = _snapshot;
    final groupId = _selectedGroupId;
    if (snapshot == null || groupId == null) return;
    final currentGroup = snapshot.groupById(groupId);
    final picked = await showFavoriteFolderPicker(
      context,
      groups: [
        for (final group in snapshot.groups)
          if (group.groupId != groupId)
            (
              groupId: group.groupId,
              displayName: group.displayName,
              isDefault: group.isDefault,
              folders: [
                for (final folder in snapshot.foldersOf(group.groupId))
                  (
                    folderName: folder.folderName,
                    count: snapshot.countOf(folder.folderName),
                  ),
              ],
            ),
      ],
      title: '把哪些收藏夹移入「${currentGroup?.displayName ?? '当前分组'}」',
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    final targetName = currentGroup?.displayName ?? '当前分组';
    final ok = await _runGroupOperation(
      () => FavoriteGroupUiBridge.moveFolders(
        folders: picked,
        targetGroupId: groupId,
      ),
      failureLabel: '移动收藏夹失败',
    );
    if (ok && mounted) {
      showFavoriteGroupMessage(
        context,
        picked.length == 1
            ? '「${picked.single}」已移动到「$targetName」'
            : '${picked.length} 个收藏夹已移动到「$targetName」',
      );
    }
  }

  /// 空组里点「复制到」以外的补充入口：从全库挑夹复制到当前组。
  Future<void> _pickAndCopyFolders() async {
    final snapshot = _snapshot;
    if (snapshot == null) return;
    final picked = await showFavoriteFolderPicker(
      context,
      groups: [
        for (final group in snapshot.groups)
          (
            groupId: group.groupId,
            displayName: group.displayName,
            isDefault: group.isDefault,
            folders: [
              for (final folder in snapshot.foldersOf(group.groupId))
                (
                  folderName: folder.folderName,
                  count: snapshot.countOf(folder.folderName),
                ),
            ],
          ),
      ],
      title: '把哪些收藏夹复制到当前分组',
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    await _copyFolders(picked);
  }

  @override
  Widget build(BuildContext context) {
    // 顶栏放大镜只搜当前夹的只读镜像（124 §124.10 F2）：每次 build 同步一次
    // （= 当前夹；远程视图不参与本地单夹搜索 → null），不依赖每个切夹入口各自
    // 记得写；`dispose` 时清 null（离开收藏 tab 后顶栏搜索回全局）。
    MainFavoritesPage._currentSearchFolder =
        _isRemoteView ? null : _currentFolder;
    // **不要**因为 _loading 就替换整页。
    //
    // _loading 的语义是"正在加载收藏夹列表"（只在切换本地/远程视图与手动刷新
    // 远程时置位），所以它只该影响**内容区与收藏夹区域**。早先这里是
    // `if (_loading) return Center(CircularProgressIndicator())`，于是远程库响应慢
    // 时整页变成一个转圈：顶栏、本地/远程切换、操作区全部不可用，网络一直不返回
    // 就永远转下去，用户只能断开连接 —— 真机反馈正是这个现象。
    return PopScope(
      // 返回键优先级：多选、夹内容页、网络区展开、正常退出。
      // - 多选中：`canPop: false`，回调里先退出多选、**不 pop**（用户原话
      //   「选中状态下返回一次应该是退出多选状态」）；
      // - 夹内漫画多选：`canPop: false`，回调里先退多选、**不 pop**；
      // - 夹内容页：`canPop: false`，回调里退回夹列表（原逻辑）；
      // - 否则可 pop。
      //
      // 两个多选层都要进 `canPop` 判据：`canPop: true` 时 Flutter 不会调
      // `onPopInvokedWithResult`（直接 pop），回调里的拦截根本轮不到。
      //
      // 注意顺序：**分组多选 → 夹内漫画多选 → 退夹**。夹页里这两层不会同时成立
      // （夹页没有分组多选栏），但都写上才不会被将来的改动漏掉。
      canPop: !_groupFlowSelecting &&
          !(_currentFolder != null && _comicSelection.isSelecting) &&
          _currentFolder == null &&
          !(_networkSourcesExpanded && _canExpandSources),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        // 该回调会被通知给同一路由上的**所有** PopEntry，所以网络收藏视图
        // （`_currentFolder == null`，由 NetworkFavoriteWidget 自己消费返回）下
        // 这里也会被调到。没有这一层时就什么都不做，否则会平白把抽屉顶开、
        // 与子组件的收起/退出逻辑打架。
        //
        // ① 分组多选优先：先让 pager 自己退出多选（它会回调
        // `onEnterSelectionChanged(false)`，`_groupFlowSelecting` 随之归位），
        // 这一拍**不 pop**；再按一次返回才走后面的层。
        if (_groupFlowSelecting) {
          _groupSelection.requestExit();
          return;
        }
        // ② 夹内**漫画**多选：同样先退多选、不 pop。
        // 218 之前这里缺这一层 —— 夹页里多选着漫画按返回会直接退出整个夹
        // （用户原话「收藏夹内的多选，返回是直接退出这块，而不是退出多选模式」）。
        if (_currentFolder != null && _comicSelection.isSelecting) {
          _comicSelection.requestExit();
          return;
        }
        if (_networkSourcesExpanded && _canExpandSources) {
          setState(() => _setNetworkSourcesExpanded(false));
          return;
        }
        // ③ 才轮到"退出夹内容页"。
        if (_currentFolder == null) return;
        // 从文件夹内容页退回文件夹列表
        setState(() {
          _currentFolder = null;
          // 回到夹列表页：本地恒展开（整页滚动流），远程沿用旧语义（展开抽屉）。
          _foldersExpanded = _isRemoteView || _drawerVisible;
          _FavoritesPageSession.currentFolder = null;
          _FavoritesPageSession.foldersExpanded = _foldersExpanded;
        });
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final drawerHeight = constraints.maxHeight > _kSecondaryTopBarHeight
              ? constraints.maxHeight - _kSecondaryTopBarHeight
              : 0.0;

          return Stack(
            children: [
              Positioned(
                top: _kSecondaryTopBarHeight,
                left: 0,
                right: 0,
                bottom: 0,
                child: _buildContent(),
              ),
              Positioned(
                top: _kSecondaryTopBarHeight,
                left: 0,
                right: 0,
                height: drawerHeight,
                child: ClipRect(
                  child: IgnorePointer(
                    ignoring: !_drawerVisible,
                    child: AnimatedOpacity(
                      duration: _kDrawerAnimationDuration,
                      curve: Curves.easeInOutCubic,
                      opacity: _drawerVisible ? 1 : 0,
                      child: AnimatedSlide(
                        duration: _kDrawerAnimationDuration,
                        curve: Curves.easeInOutCubic,
                        offset:
                            _drawerVisible ? Offset.zero : const Offset(0, -1),
                        child: _buildFoldersDrawer(context, drawerHeight),
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: _dragRegion('pull-header', _buildTopBar(context)),
              ),
              // ── 网络源区展开/折叠悬浮按钮（81 号计划）────────────────────
              //
              // ## 为什么是 Stack 里的 Positioned，不是 `Scaffold.floatingActionButton`
              //
              // 本页根不是 `Scaffold`（`PopScope → LayoutBuilder → Stack`），没有
              // FAB 槽位；也不便新套一层 `Scaffold`——那会多出一层
              // `Material`/`MediaQuery` 并把已有抽屉的几何重新算一遍。所以按计划
              // §4「若页面结构不便挂 FAB，用 `Stack + Positioned` 叠在右下」。
              //
              // ## 为什么不能塞进抽屉子树
              //
              // 抽屉用 `ClipRect + IgnorePointer + AnimatedOpacity + AnimatedSlide`
              // 隐藏（进夹/进源时它会整体滑走并变透明）。塞进去等于"进夹后按钮也
              // 消失"，而按钮本该在夹内容页里仍然可用（那是用户最想快速跳到源列表
              // 的地方之一）。放在 Stack 最上层、顶栏之下，两层都覆盖。
              //
              // ## 落点
              //
              // 数值依据见 `network_sources_toggle_fab.dart` 文件头：按钮底边距
              // 安全区下沿 [networkSourcesToggleFabBottomInset] = 20 dp，右侧
              // [networkSourcesToggleFabEdgeInset] = 16 dp；由控件自己的
              // `SafeArea + Padding` 实现，这里只负责"靠右下角"。
              //
              // ## 什么时候不挂
              //
              // - 远程视图：那边没有分组/夹网格这套布局，展开态没有意义；
              // - 进入某个源 / 进入某个夹：内容区是另一片界面，按钮点了只会把
              //   网络源区（已经被 `_drawerVisible` 收起）铺开，用户看到的仍是
              //   当前内容 —— 不如不出现，避免"按了没反应"。
              if (!App.isMobile && _canExpandSources)
                _buildNetworkSourcesToggle(context),
            ],
          );
        },
      ),
    );
  }

  /// 右下角的网络源展开/折叠按钮。
  ///
  /// ## 手势冲突怎么处理（展开态）
  ///
  /// 展开态时网络源栅格铺满抽屉区域，本按钮叠在右下角，与"滚到底时的最后一行
  /// 右格"几何重叠。两条要求同时成立：① 长按任一源就能拖动（主路径）；
  /// ② 按钮仍要能点（那是"折叠回去看操作区"最直观的入口）。
  ///
  /// 取舍：**按钮保持可点**，冲突用布局余量消掉而不是用 `IgnorePointer` 硬切。
  /// 列表底部留了 [kNetworkSourcesListBottomPadding]（80 = 按钮 56 + 24），
  /// 所以最后一行可以滚到按钮上方；源多时可滚、源少时最后一行的下沿离屏底
  /// 仍有 80 dp，按钮只压住"那一行下方的空白"。按钮与条目的水平间距由
  /// 栅格的 12 dp 右边距 + 按钮自带 16 dp 右边距共同保证（不在条目上）。
  Widget _buildNetworkSourcesToggle(BuildContext context) {
    return Positioned(
      right: 0,
      // 展开时避开档位与分组，保证操作区整排都能向上拖动。
      bottom: _networkSourcesExpanded
          ? FavoritesActionRow.itemHeight + FavoriteGroupTabStrip.tabHeight
          : 0,
      child: NetworkSourcesToggleFab(
        expanded: _networkSourcesExpanded,
        onToggle: _toggleNetworkSources,
      ),
    );
  }
}

class _RemoteFavoritesComicsPageView extends StatelessWidget {
  const _RemoteFavoritesComicsPageView({
    super.key,
    required this.folder,
    required this.items,
    required this.client,
    required this.onDelete,
  });

  final String folder;
  final List<RemoteFavoriteItem> items;
  final RemoteLibraryClient? client;
  final Future<void> Function(RemoteFavoriteItem item) onDelete;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) {
      return Center(child: Text('这里什么都没有'.tl));
    }
    return CoverMotionPageHost(
      itemScopeKey: Object.hash(
        folder,
        Object.hashAll(items.map((item) => item.itemId)),
      ),
      child: GridView.builder(
        physics: const ClampingScrollPhysics(),
        gridDelegate: SliverGridDelegateWithComics(),
        itemCount: items.length,
        padding: const EdgeInsets.only(bottom: 80, left: 4, right: 4, top: 4),
        itemBuilder: (context, index) {
          final item = items[index];
          return Padding(
            padding: const EdgeInsets.all(2),
            child: _RemoteFavoriteTile(
              item: item,
              client: client,
              onDelete: () => onDelete(item),
            ),
          );
        },
      ),
    );
  }
}

class _RemoteFavoriteTile extends StatelessWidget {
  const _RemoteFavoriteTile({
    required this.item,
    required this.client,
    required this.onDelete,
  });

  final RemoteFavoriteItem item;
  final RemoteLibraryClient? client;
  final Future<void> Function() onDelete;

  Future<void> _open(BuildContext context) async {
    final remoteClient = client;
    if (remoteClient == null) {
      return;
    }
    RemoteLibraryComicItem? resolved;
    try {
      final itemId = item.itemId.trim();
      if (itemId.isNotEmpty) {
        resolved = await remoteClient.fetchItemDetail(itemId);
      } else {
        resolved = await remoteClient.findItemByCandidates(
          item.toLocalFavoriteItem().candidateDownloadIds(),
          fetchDetail: true,
        );
      }
    } on RemoteLibraryDataSourceException catch (e) {
      // Without this catch a lookup timeout escapes as an unhandled exception,
      // which tears down the current route — the user sees "tap does nothing,
      // then bounced to the me-page". Surface the real reason instead.
      if (context.mounted) {
        showOperationFeedback(context, e.message,
            kind: OperationFeedbackKind.localFavorite,
            status: OperationFeedbackStatus.failed);
      }
      return;
    } catch (e) {
      if (context.mounted) {
        showOperationFeedback(context, '打开失败：$e',
            kind: OperationFeedbackKind.localFavorite,
            status: OperationFeedbackStatus.failed);
      }
      return;
    }
    final resolvedItem = resolved;
    if (resolvedItem == null) {
      // 收藏 tab 没有 Scaffold，不能用 ScaffoldMessenger；这里走 Overlay 轻提示。
      if (context.mounted) {
        showOperationFeedback(context, '该漫画在服务端不可定位'.tl,
            kind: OperationFeedbackKind.localFavorite,
            status: OperationFeedbackStatus.failed);
      }
      return;
    }
    App.pushInner(() => resolvedItem.createReadingPage());
  }

  @override
  Widget build(BuildContext context) {
    final provider = item.coverUrl.trim().isEmpty || client == null
        ? null
        : client!.coverImageProviderForUrl(item.coverUrl,
            requestCategory: CoverOwnerKind.networkFavorite);
    return DownloadedComicTile(
      name: item.name,
      author: item.author,
      imagePath: File(''),
      imageProvider: provider,
      type: item.type.name,
      tag: item.tags,
      size: item.time,
      onTap: () => _open(context),
      onLongTap: () {
        showDialog(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text('删除'.tl),
            content: Text('要删除这个收藏吗？'.tl),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text('取消'.tl),
              ),
              TextButton(
                onPressed: () async {
                  Navigator.pop(ctx);
                  await onDelete();
                },
                child: Text('删除'.tl),
              ),
            ],
          ),
        );
      },
      onSecondaryTap: (_) {},
    );
  }
}

/// 收藏页操作区的一排按钮（本地视图 5 个、远程视图 2 个共用）。
///
/// 抽成公开组件是为了能被单独渲染后按手机逻辑宽度量一次：这一行**会在窄屏
/// 挤到换行**（真机反馈「更新卡片信息」掉到第二行），而换行与否取决于条目
/// 宽度与可用宽度的算术关系，靠看代码估宽度不可靠（见
/// `test/favorites_action_row_layout_test.dart`）。
class FavoritesActionRow extends StatelessWidget {
  const FavoritesActionRow({super.key, required this.actions});

  final List<FavoritesActionItem> actions;

  /// 条目之间的间隔（水平与垂直共用）。
  static const double spacing = 8;

  /// 条目内**文字上下各留**的呼吸量。
  ///
  /// 条目高度不再是写死的 82 dp（那会在图标+文字实际只占 54 dp 时于上下各留
  /// 约 14 dp 空白 —— 用户 229 反馈「操作区与分组栏之间有空白的间距」，
  /// 实测其中 13.5 dp 就来自这里）。改成按内容算：
  ///
  /// `图标 28 + 图标与文字间距 10 + 文字行高 + 上下各本值`
  ///
  /// 4 dp 是必要的触控余量（条目本身还有 `itemMinWidth` 保证横向触控区），
  /// 同时保留一点点视觉呼吸，不与分组栏贴死。
  static const double itemVerticalPadding = 4;

  /// 条目宽度上限（原来写死的宽度）。
  static const double itemMaxWidth = 72;

  /// 条目宽度下限：宽度也是触控区域的一边，
  /// 52 dp 保证可点区域仍远大于 40 dp 的可用下限。
  static const double itemMinWidth = 52;

  /// 图标尺寸与图标到文字的间距（[FavoritesActionItem] 内部与高度计算
  /// [itemHeightFor] 共用，两边必须一致）。
  static const double iconSize = 28;
  static const double iconLabelGap = 10;

  /// **1 倍字号下操作区单行的基准高度**（= [itemHeightFor] 在 1x 的实测值）。
  ///
  /// 用途有两个，都只当**锚点**，不要拿它去布局：
  /// 1. 测试守"没有折成多行"（`_rowHeight ≈ itemHeight`）与"大字号确实变高"
  ///    （`_rowHeight > itemHeight`），见
  ///    `test/favorites_action_row_layout_test.dart`；
  /// 2. 读代码时有个"正常一行大概多高"的参照。
  ///
  /// ⚠️ 实际布局必须用 [itemHeightFor]（按当帧字号算）。两者在 1x 下必须相等，
  /// 否则测试的"≈ 基准"会失效 —— 改 [itemVerticalPadding] / 图标尺寸 / 字号时
  /// **同步改这个值**（`favorites_action_row_layout_test` 会立刻发现不一致）。
  static const double itemHeight = 63.0;

  /// 条目的**真实内容高度**：图标 + 间距 + 文字（可能多行）+ 上下
  /// [itemVerticalPadding]。
  ///
  /// 两个细节都必须照实际渲染来量，否则 2 倍字号 + 窄屏会
  /// `RenderFlex overflowed`（实测溢出 26 px）：
  ///
  /// 1. **允许换行**（`maxLines: null`）：320 dp 屏 + 2 倍字号时条目只有 ~52 dp
  ///    宽，4 个字的「更新信息」会折成两行；
  /// 2. **按条目真实可用宽度排版**：文字外层还有 `itemHorizontalPadding` 的
  ///    左右内边距，必须扣掉，否则按整宽量只算出一行。
  ///
  /// 1 倍字号下约 `28 + 10 + 17 + 8 = 63` dp，与 [itemHeight] 一致
  /// （此前写死 82 ⇒ 上下各多 9.5 dp，用户 229 看到的那段空白）。
  static double itemHeightFor(
    BuildContext context,
    List<FavoritesActionItem> actions,
    double itemWidth,
  ) {
    final labelStyle = Theme.of(context).textTheme.bodyMedium?.copyWith(
          fontSize: 12,
        );
    final textScaler = MediaQuery.textScalerOf(context);
    // 文字直接用条目宽：`FavoritesActionItem` 内部没有左右内边距（图标与文字
    // 都是整条目宽居中），两边必须一致，否则会算少一行、`Column` 溢出。
    final textWidth = math.max(1.0, itemWidth);
    // 取所有文案里最高的那个：同一行条目等高，不能被最长的那个撑破。
    var textHeight = 0.0;
    for (final action in actions) {
      final painter = TextPainter(
        text: TextSpan(text: action.label, style: labelStyle),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
        maxLines: null,
        textAlign: TextAlign.center,
      )..layout(maxWidth: textWidth);
      if (painter.height > textHeight) textHeight = painter.height;
      painter.dispose();
    }
    return iconSize + iconLabelGap + textHeight + itemVerticalPadding * 2;
  }

  @override
  Widget build(BuildContext context) {
    if (actions.isEmpty) {
      return const SizedBox.shrink();
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        // 换行的真正原因不是文案长，而是条目宽度写死 72 dp：5 个条目固定要
        // 5×72+4×8=392 dp 内容宽，加上页面左右各 12 dp 内边距就是 416 dp，
        // 而主流手机只有 360~414 dp —— 第 5 个必然被挤到第二行。
        // 所以这里按可用宽度均分条目：宽度以 itemMaxWidth 封顶（远程视图只有
        // 2 个条目，不该被拉宽），向下取整以留出余量（刚好卡住时浮点误差会把
        // 最后一个挤下去）。
        final available = constraints.maxWidth - spacing * (actions.length - 1);
        final itemWidth = (available / actions.length)
            .clamp(itemMinWidth, itemMaxWidth)
            .floorToDouble();
        // 高度依赖条目宽度（窄屏 + 大字号会折行），所以必须在拿到 itemWidth 后算。
        final itemHeight = itemHeightFor(context, actions, itemWidth);
        return Wrap(
          spacing: spacing,
          runSpacing: spacing,
          children: [
            for (final action in actions)
              SizedBox(
                width: itemWidth,
                height: itemHeight,
                child: action,
              ),
          ],
        );
      },
    );
  }
}

/// 操作区里的一个按钮：图标在上、文字在下。
///
/// 宽度由 [FavoritesActionRow] 按可用宽度分配，这里只描述内容。
class FavoritesActionItem extends StatelessWidget {
  const FavoritesActionItem({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.tooltip,
    this.enabled = true,
  }) : flashOnly = false;

  /// 「只闪烁指引」档：图标不变，但**语义只是闪一下**（81 号计划展开态下的
  /// 「排序」）。它只影响 [enabled] 之外的**可读性标记**，不改布局也不改尺寸。
  ///
  /// 为什么不另立一个枚举字段而要拆构造器：调用点读起来就是"这一项此刻是
  /// flash-only"，测试与后续维护不必去拼布尔组合。
  const FavoritesActionItem.flashOnly({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.tooltip,
  })  : enabled = true,
        flashOnly = true;

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  /// 文案为放下一行而被缩短时，用完整语义兜底（长按/悬停可见）。
  final String? tooltip;

  /// 是否可点。`false` = **置灰且不可点**（81 号计划：展开网络源时除「排序」
  /// 外的按钮都置灰）。
  ///
  /// 置灰视觉全部从 `colorScheme` 派生：图标/文字用
  /// `onSurface.withValues(alpha: 0.38)`（Material 3 禁用态的口径），
  /// **不写死色值**。尺寸/布局一个像素都不变（否则操作区会随状态跳高。
  /// 高度算式 [FavoritesActionRow.itemHeightFor] 不读这个字段）。
  final bool enabled;

  /// 这一项此刻是否只是"闪烁指引"入口（见 [FavoritesActionItem.flashOnly]）。
  final bool flashOnly;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    // 禁用色从主题派生（M3 规范：`onSurface` @ 38%）。不用
    // `Theme.of(context).disabledColor`：那是 M2 遗留槽，取值随主题实现变化。
    final disabledColor = scheme.onSurface.withValues(alpha: 0.38);
    final item = InkWell(
      borderRadius: BorderRadius.circular(12),
      // 置灰时把回调置 null：`InkWell` 自己就不响应点击，也不会画涟漪。
      onTap: enabled ? onTap : null,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            icon,
            size: FavoritesActionRow.iconSize,
            color: enabled ? scheme.primary : disabledColor,
          ),
          const SizedBox(height: FavoritesActionRow.iconLabelGap),
          Text(
            label,
            textAlign: TextAlign.center,
            // 从主题派生：裸 `TextStyle(fontSize: 12)` 会丢掉 `fontFamily`，
            // 中文在某些机型上会渲染成豆腐块（81 号计划执行约束）。
            style: theme.textTheme.bodyMedium?.copyWith(
              fontSize: 12,
              color: enabled ? null : disabledColor,
            ),
          ),
        ],
      ),
    );
    final tip = tooltip;
    return tip == null ? item : Tooltip(message: tip, child: item);
  }
}

class _FolderTile extends StatelessWidget {
  const _FolderTile({
    required this.folder,
    required this.count,
    required this.selected,
    required this.onTap,
    required this.onMenu,
  });
  final String folder;
  final int count;
  final bool selected;
  final VoidCallback onTap;
  final void Function(Offset position) onMenu;

  @override
  Widget build(BuildContext context) {
    final selectedColor = selected
        ? Theme.of(context).colorScheme.surfaceContainerHigh
        : Colors.transparent;

    return GestureDetector(
      onLongPressStart: (details) => onMenu(details.globalPosition),
      onSecondaryTapDown: (details) => onMenu(details.globalPosition),
      behavior: HitTestBehavior.opaque,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: selectedColor,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            children: [
              Icon(
                Icons.folder,
                size: 24,
                color: Theme.of(context).colorScheme.secondary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  folder,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 15),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                constraints: const BoxConstraints(minWidth: 28),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.primaryContainer,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '$count',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onPrimaryContainer,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 通用「拖动排序」页：只负责让用户排出新顺序，**返回**给调用方保存。
///
/// 旧实现把保存放在 `dispose()` 里（同步 `updateOrder`），有两个问题：
/// 1. 页面已经销毁，失败无处提示，用户以为已保存；
/// 2. 同步写入不等待持久完成，重启可能丢顺序。
/// 现在保存由调用方 `await` 组服务，本页只返回列表。
class _FoldersReorderPage extends StatefulWidget {
  const _FoldersReorderPage({
    required this.folders,
    this.title = '排序',
  });

  final List<String> folders;
  final String title;

  @override
  State<_FoldersReorderPage> createState() => _FoldersReorderPageState();
}

class _FoldersReorderPageState extends State<_FoldersReorderPage> {
  late List<String> folders = List<String>.from(widget.folders);
  final _scrollController = ScrollController();
  bool changed = false;
  bool _finished = false;

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _finish() {
    if (_finished || ModalRoute.of(context)?.isCurrent != true) return;
    _finished = true;
    Navigator.of(context).pop(changed ? List<String>.of(folders) : null);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<List<String>>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _finish();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.title.tl),
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: _finish,
          ),
          actions: [
            TextButton(
              onPressed: _finish,
              child: Text('保存'.tl),
            ),
          ],
        ),
        body: ReorderableBuilder(
          scrollController: _scrollController,
          longPressDelay: const Duration(milliseconds: 150),
          onReorder: (reorderFunc) {
            changed = true;
            setState(() {
              folders = reorderFunc(folders) as List<String>;
            });
          },
          dragChildBoxDecoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
          ),
          builder: (children) {
            return GridView(
              controller: _scrollController,
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
              // 2026-12-08 用户反馈「排序页收藏夹变成单列了，恢复一下」：
              // 原来是 `maxCrossAxisExtent: 360`，而手机竖屏可用宽只有
              // `390 - 16*2 = 358 < 360` ⇒ **必然只有一列**（每个夹占满整行）。
              // 改成 200：手机竖屏 `358 / 200 = 1.79` ⇒ 两列；平板/横屏更宽
              // 时自动变 3~4 列，与收藏夹网格的多列观感一致。
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 200,
                mainAxisExtent: 64,
                mainAxisSpacing: 8,
                crossAxisSpacing: 16,
              ),
              children: children,
            );
          },
          children: List.generate(
            folders.length,
            (index) => Material(
              key: ValueKey(folders[index]),
              color: Colors.transparent,
              child: Row(
                children: [
                  const SizedBox(width: 16),
                  Icon(
                    Icons.folder,
                    color: Theme.of(context).colorScheme.secondary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      folders[index],
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 12),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 分组排序页：拖动后返回新的 groupId 顺序（保存由调用方 await）。
class _FavoriteGroupsReorderPage extends StatefulWidget {
  const _FavoriteGroupsReorderPage({required this.groups});

  /// 按当前显示顺序给出的 `(groupId, label)`。
  final List<({String groupId, String label})> groups;

  @override
  State<_FavoriteGroupsReorderPage> createState() =>
      _FavoriteGroupsReorderPageState();
}

class _FavoriteGroupsReorderPageState
    extends State<_FavoriteGroupsReorderPage> {
  late List<({String groupId, String label})> groups =
      List<({String groupId, String label})>.of(widget.groups);
  final _scrollController = ScrollController();
  bool changed = false;
  bool _finished = false;

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _finish() {
    if (_finished || ModalRoute.of(context)?.isCurrent != true) return;
    _finished = true;
    Navigator.of(context).pop(
      changed ? [for (final group in groups) group.groupId] : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<List<String>>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _finish();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text('分组排序'.tl),
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: _finish,
          ),
          actions: [
            TextButton(onPressed: _finish, child: Text('保存'.tl)),
          ],
        ),
        body: ReorderableBuilder(
          scrollController: _scrollController,
          longPressDelay: const Duration(milliseconds: 150),
          onReorder: (reorderFunc) {
            changed = true;
            setState(() {
              groups =
                  reorderFunc(groups) as List<({String groupId, String label})>;
            });
          },
          dragChildBoxDecoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
          ),
          builder: (children) => GridView(
            controller: _scrollController,
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 360,
              mainAxisExtent: 64,
              mainAxisSpacing: 8,
              crossAxisSpacing: 16,
            ),
            children: children,
          ),
          children: List.generate(
            groups.length,
            (index) => Material(
              // ReorderableBuilder 要求 ValueKey；组 ID 稳定即可。
              key: ValueKey(groups[index].groupId),
              color: Colors.transparent,
              child: Row(
                children: [
                  const SizedBox(width: 16),
                  Icon(
                    Icons.folder_special_outlined,
                    color: Theme.of(context).colorScheme.secondary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      groups[index].label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 12),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 仅在启用的区域接管上滑；收起态还可在「外层在顶部」时下拉展开。
/// 滚到中间时向下起手仍归外层收藏夹列表滚动。
/// 一旦已接手，反向滑动仍更新进度，不把手势交回外层。
class _PanelDrag extends VerticalDragGestureRecognizer {
  /// 收起态允许「顶部下拉展开」；展开态操作行只接上滑，恒为 false。
  bool allowDownward = false;

  /// 外层收藏夹列表此刻是否在顶部（只有这时下拉才算展开）。
  bool Function()? canPullDownFromTop;

  @override
  bool hasSufficientGlobalDistanceToAccept(
      PointerDeviceKind kind, double? touchSlop) {
    final slop = computeHitSlop(kind, gestureSettings);
    if (-globalDistanceMoved > slop) return true;
    return allowDownward &&
        globalDistanceMoved > slop &&
        (canPullDownFromTop?.call() ?? false);
  }
}

/// 高度变化只重新布局网格，保留同一个滚动控制器、排序和条目状态。
class _NetworkSourcesSection extends StatelessWidget {
  const _NetworkSourcesSection({
    required this.expanded,
    required this.sources,
    required this.progress,
    required this.dragging,
    required this.flashToken,
    required this.expandedHeight,
    required this.onReorder,
    required this.onTapSource,
    this.onTravel,
  });

  final bool expanded;
  final List<ComicSource> sources;
  final Animation<double> progress;
  final bool dragging;
  final int flashToken;

  /// 展开态目标高度（抽屉可用高度）。收起态不用它。
  final double expandedHeight;
  final void Function(List<String>) onReorder;
  final void Function(ComicSource) onTapSource;

  /// 布局时回填「展开 − 收起」的高度差（dp），供拖动按 1:1 换算进度。
  /// 只在 build 里赋值，不调 setState。
  final ValueChanged<double>? onTravel;

  /// 收起态最多显示的**行数**（用户 2026-12-11："平时就显示前三行"）。
  ///
  /// ⚠️ 是行不是源：行里放几个源取决于列数（[collapsedColumns]），手机两列
  /// ⇒ 最多 6 个源；宽屏列数更多（1000 dp 三列 = 9 个，1400 dp 五列 = 15 个）。
  /// 超出部分只在展开态可见。
  static const int kCollapsedMaxRows = 3;

  /// 收起态栅格的列数。
  ///
  /// ⚠️ 两件事必须都对，否则高度和实际排布会错位（表现：最后一行被裁一半，
  /// 或折叠态下面空出半截）：
  ///
  /// 1. [sectionWidth] 是 `LayoutBuilder` 给的**整段宽度**（未扣内边距）。
  ///    栅格在 `Padding(左右各 [kNetworkSourcesListHorizontalPadding])` 里，真正参与
  ///    计算的是扣完之后的宽度。
  /// 2. 公式必须与 `SliverGridDelegateWithMaxCrossAxisExtent` **逐字一致**：
  ///
  ///    ```text
  ///    crossAxisCount = ceil(crossAxisExtent / (maxCrossAxisExtent + crossAxisSpacing))
  ///    ```
  ///
  ///    （见 `flutter/lib/src/rendering/sliver_grid.dart` 的 `getLayout`。）
  ///    **间距要算进分母**：先前这里写的是 `ceil(宽度 / 320)`、漏了间距，
  ///    在 1000 dp 宽屏上算出 4 列而栅格实际只排 3 列 ⇒ 高度按 4 列算得出 3 行、
  ///    栅格却要 4 行 ⇒ 第 4 行被 `ClipRect` 裁掉。
  /// 3. **不设列数上限**。原先有个 `clamp(1, 4)`，但 `maxCrossAxisExtent` 这个
  ///    delegate 本身不封顶：1400 dp 时栅格真排 5 列，而 clamp 后的计算说 4 列
  ///    ⇒ 又回到"高度和排布不同口径"。宽度直接由屏宽决定，栅格有多少列，
  ///    这里就必须算多少列。
  static int collapsedColumns(double sectionWidth) {
    final contentWidth = sectionWidth - kNetworkSourcesListHorizontalPadding * 2;
    if (!contentWidth.isFinite || contentWidth <= 0) return 1;
    final columns = (contentWidth /
            (kNetworkSourcesGridMaxCrossAxisExtent + kNetworkSourcesGridCrossAxisSpacing))
        .ceil();
    // 下限 1 是栅格自身的约束（列数为 0 时子项宽度无解），也是公式里
    // `math.max(1, ...)` 那一句的同义。
    return columns < 1 ? 1 : columns;
  }

  /// 收起态栅格**实际渲染的行数**（已按 [kCollapsedMaxRows] 截断）。
  ///
  /// 高度和 `itemCount` 都从这里出发，不再各算一份。
  static int collapsedRows(double sectionWidth, int sourceCount) {
    final columns = collapsedColumns(sectionWidth);
    return (sourceCount / columns).ceil().clamp(0, kCollapsedMaxRows);
  }

  /// 三行视口内容量，供不同宽度的布局回归测试核对。
  static int collapsedVisibleCount(double sectionWidth, int sourceCount) {
    final columns = collapsedColumns(sectionWidth);
    final visible = collapsedRows(sectionWidth, sourceCount) * columns;
    return visible < sourceCount ? visible : sourceCount;
  }

  /// 收起态内容高度（栅格本身，不含标题行——标题「网络」由外层抽屉的 sliver
  /// 渲染，**不在本区域内**）。
  ///
  /// 用 [collapsedRows] 而不是"全部源的行数"，这样 18 个源也只占 3 行；源数
  /// 不足 3 行时（如 4 个源两列 = 2 行）只按 2 行算，不留空白。
  static double _collapsedHeight(double maxWidth, int sourceCount) {
    final rows = collapsedRows(maxWidth, sourceCount);
    if (rows == 0) return kNetworkSourcesCollapsedBottomPadding;
    return rows * kNetworkSourcesGridMainAxisExtent +
        (rows - 1) * kNetworkSourcesGridMainAxisSpacing +
        kNetworkSourcesCollapsedBottomPadding;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final collapsed = _collapsedHeight(constraints.maxWidth, sources.length);
      final full = math.max(0.0, expandedHeight);
      final travel = full - collapsed;
      if (travel > 1) onTravel?.call(travel);
      return AnimatedBuilder(
        animation: progress,
        builder: (context, child) => SizedBox(
          key: const ValueKey('network-sources-section'),
          height: collapsed + (full - collapsed) * progress.value,
          child: child,
        ),
        child: NetworkSourcesReorderList(
          expanded: expanded,
          dragging: dragging,
          sources: sources,
          flashToken: flashToken,
          onReorder: onReorder,
          onOpenSource: onTapSource,
        ),
      );
    });
  }
}

/// 「更新卡片信息」弹窗**标题行右侧**的自动更新开关（124 §124.2 / §124.10 F3）。
///
/// 一行紧凑结构：`自动更新信息 [Switch] ⓘ` —— 描述不再占版面，点击 ⓘ 在浮窗
/// （`AlertDialog`）里显示「只更新缺封面或还没更新过的收藏；失败 12 小时后重试」。
/// 默认开、全局 prefs（`local_favorite_auto_update_enabled`）；点选即持久化。
/// 这里只改开关，不会立刻补跑当前夹的全部条目 —— 自动更新只在之后「封面
/// 解析不到 / 点击」条目时由队列按新开关判断（关掉即不再入队，已排队的仍会完成）。
class _FavoriteAutoUpdateSwitch extends StatefulWidget {
  const _FavoriteAutoUpdateSwitch({required this.initialValue});

  final bool initialValue;

  @override
  State<_FavoriteAutoUpdateSwitch> createState() =>
      _FavoriteAutoUpdateSwitchState();
}

class _FavoriteAutoUpdateSwitchState extends State<_FavoriteAutoUpdateSwitch> {
  late bool _value = widget.initialValue;

  Future<void> _onChanged(bool value) async {
    setState(() => _value = value);
    await saveLocalFavoriteAutoUpdateEnabled(value);
  }

  Future<void> _showInfo() async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey<String>('local-favorite-auto-update-info-dialog'),
        title: Text('自动更新信息'.tl),
        content: Text('只更新缺封面或还没更新过的收藏；失败 12 小时后重试'.tl),
        actions: [
          TextButton(
            key: const ValueKey<String>('local-favorite-auto-update-info-close'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text('知道了'.tl),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 标题行要紧凑：收掉 M3 Switch / IconButton 默认的 48dp 触控外扩，整组约
    // 32dp 高；360dp 下「更新卡片信息」+ 本组 trailing 能一行放完（§124.10 F3）。
    return Theme(
      data: theme.copyWith(
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('自动更新信息'.tl, style: theme.textTheme.bodySmall),
          const SizedBox(width: 2),
          Switch(
            key: const ValueKey<String>('local-favorite-auto-update-switch'),
            value: _value,
            onChanged: _onChanged,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          IconButton(
            key: const ValueKey<String>('local-favorite-auto-update-info-button'),
            tooltip: '自动更新说明'.tl,
            onPressed: _showInfo,
            icon: const Icon(Icons.info_outline, size: 18),
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
          ),
        ],
      ),
    );
  }
}

/// 夹内漫画列表的滚动协调器（124 §124.10 F1）。
///
/// 只做一件事：把列表里的滚动通知翻译成「开始滚动 / 滚停（`ScrollEndNotification`，
/// 防抖在宿主）/ 卸载」三类回调，交给宿主去暂停 / 恢复自动更新队列与挂起刷新。
///
/// 为什么用独立 StatefulWidget 而不是在宿主 `_buildContent` 直接包
/// `NotificationListener`：**卸载兜底**。切夹、退夹、进网络源、页面销毁都会先
/// dispose 本组件 —— 宿主在这里恢复队列、丢弃挂起刷新，不必在每个切夹入口
/// 各记一次清理（漏一个就会让队列永远暂停 / 旧夹的 pending 刷到新夹）。
/// 只关心 `depth == 0` 的**纵向**滚动：即夹内 `GridView` 自己（多选工具栏等
/// 其它横向滚动不参与）；通知继续向上冒泡，不拦截。
class _ComicsScrollAutoUpdateScope extends StatefulWidget {
  const _ComicsScrollAutoUpdateScope({
    super.key,
    required this.onScrollStarted,
    required this.onScrollEnded,
    required this.onDisposed,
    required this.child,
  });

  final VoidCallback onScrollStarted;
  final VoidCallback onScrollEnded;
  final VoidCallback onDisposed;
  final Widget child;

  @override
  State<_ComicsScrollAutoUpdateScope> createState() =>
      _ComicsScrollAutoUpdateScopeState();
}

class _ComicsScrollAutoUpdateScopeState
    extends State<_ComicsScrollAutoUpdateScope> {
  @override
  void dispose() {
    widget.onDisposed();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        // 只处理夹内 GridView 自己的纵向滚动（见类注释）。
        if (notification.depth != 0) return false;
        if (notification.metrics.axis != Axis.vertical) return false;
        if (notification is ScrollStartNotification) {
          widget.onScrollStarted();
        } else if (notification is ScrollEndNotification) {
          widget.onScrollEnded();
        }
        return false;
      },
      child: widget.child,
    );
  }
}
