import 'package:flutter/material.dart';

import 'favorite_group_actions.dart';
import 'favorite_group_folder_tile.dart';
import 'favorite_group_tab_strip.dart';

/// 组内容页里的一格收藏夹（显示所需的最小数据）。
///
/// 与 [FavoriteGroupTab] 一样只描述显示：真正的归属/顺序来自组服务快照，
/// 由调用方映射成这个结构，因此本文件不 import 任何数据层。
@immutable
class FavoriteGroupFolder {
  const FavoriteGroupFolder({
    required this.folderName,
    required this.count,
  });

  /// 逻辑夹名（跨库同名合并后的显示身份，也是 legacy 表名）。
  final String folderName;

  /// 该夹的条目数（快照里算好，页面不查库）。
  final int count;
}

/// 一个组及其收藏夹；顺序即显示顺序。
@immutable
class FavoriteGroupSection {
  const FavoriteGroupSection({
    required this.groupId,
    required this.label,
    required this.isDefault,
    required this.folders,
  });

  final String groupId;
  final String label;
  final bool isDefault;
  final List<FavoriteGroupFolder> folders;

  /// 页签条用的投影。
  FavoriteGroupTab toTab() => FavoriteGroupTab(
        groupId: groupId,
        label: label,
        isDefault: isDefault,
        folderCount: folders.length,
      );
}

/// 就地选目标态里正在执行的动作。
enum _PickAction {
  move,
  copy;

  /// 底栏按钮与提示文案。
  String get verb => this == _PickAction.move ? '移动' : '复制';
}

/// 「退出多选」的外部请求通道（页面 → pager 的**命令**，不是 pager → 页面的通知）。
///
/// 为什么需要它：系统返回键被收藏页的 `PopScope` 拦下时，要退的是 pager 的
/// 多选态（`_selecting` / `_selected` / `_pickingAction` 都是它的私有状态）。
/// 页面自己把 `_groupFlowSelecting` 置 false 只会让**高度算式**以为退出了，
/// 而 pager 的多选栏与夹高亮还在 —— 两份状态立刻不一致。
///
/// 用法：页面持有实例并传给 [FavoriteGroupPager.selectionController]，返回键
/// 回调里调 [requestExit]；pager 在 `initState`/`dispose` 里自己挂/摘处理器。
class PagerSelectionController {
  VoidCallback? _exitHandler;

  /// pager 是否已挂上处理器（未挂时 [requestExit] 是 no-op）。
  bool get isAttached => _exitHandler != null;

  /// 请 pager 退出多选（连同选目标态一起取消）。
  ///
  /// 没在多选态时是 no-op —— 返回键那条路自己会判断"该不该拦"，这里不重复判。
  void requestExit() => _exitHandler?.call();

  void _attach(VoidCallback handler) => _exitHandler = handler;

  void _detach(VoidCallback handler) {
    if (identical(_exitHandler, handler)) _exitHandler = null;
  }
}

/// 收藏页「组 → 夹」两级的组内容区：组页签条 + 按组分页的夹网格。
///
/// ## 权威状态是 groupId，不是页码
///
/// 页码只是 [sections] 顺序的投影。组被增删/重排后页码会漂移，所以：
/// - 点击页签 → [onGroupSelected] 回传 groupId；
/// - 横滑翻页 → 同样回传目标页对应的 groupId（经 [_handlePageChanged]）；
/// - 外部改了 [selectedGroupId]（例如删掉当前组后回到默认组）→ 本组件把
///   pager 跳到新组所在页。
///
/// 三者汇合成同一个入口，不会出现「页签高亮 A、内容显示 B」。
///
/// ## 切组不做任何数据动作
///
/// 这里**不发请求、不 init、不 refresh**：内容完全由 [sections] 决定。
/// 上游只在结构变化或条目变化时换一份 sections；切组只是换显示。
///
/// ## 滚动归属：整页一个滚动区
///
/// 本组件被放进收藏页抽屉的 `CustomScrollView`（`SliverToBoxAdapter`）里，
/// 因此**自己不滚**：夹网格是 `shrinkWrap` + `NeverScrollableScrollPhysics`，
/// 夹多时页面变长、跟着整页滚。由此带来两个必须记住的结论：
///
/// - 换组回来落在**该组顶部**，不再记忆上次的滚动偏移（用户已明确接受）；
/// - 不要再给夹网格加回 `PageStorageKey`：它的偏移没有独立展示意义。
///
/// 注意 `NeverScrollableScrollPhysics` 只禁止用户拖动，**不会**把
/// `maxScrollExtent` 变成 0（`shrinkWrap` 也一样，它只影响尺寸约束）。
/// 要做回归断言请断 physics 类型或行为，不要断 `maxScrollExtent == 0`。
///
/// 夹内容页自己的滚动保留由 `ComicsPageView` 的 per-folder key 负责，不在本层。
///
/// ## 高度由调用方给（内部有两处 `Expanded`）
///
/// 本组件不接受无界高度：调用方必须先算好高度再构造。算式与
/// `FavoriteGroupPager` 内部 `_buildSectionGrid` 的列数一致，见
/// `main_favorites_page.dart` 的 `_buildGroupFlow`。
class FavoriteGroupPager extends StatefulWidget {
  const FavoriteGroupPager({
    super.key,
    required this.sections,
    required this.selectedGroupId,
    required this.onGroupSelected,
    required this.onOpenFolder,
    this.onFolderMenu,
    this.onFolderMenuAction,
    this.onCreateFolder,
    this.onMoveFolders,
    this.onCopyFolders,
    this.onMoveFoldersTo,
    this.onCopyFoldersTo,
    this.onDeleteFolders,
    this.onEnterSelectionChanged,
    this.selectionController,
    this.onSelectionBarHeightChanged,
    this.manageEntry,
    this.onGroupLongPress,
    this.structureBusy = false,
    this.loading = false,
    this.loadIssue,
    this.onRetry,
  });

  /// 按显示顺序排好的组；至少有一个（默认组恒存在）。
  final List<FavoriteGroupSection> sections;

  /// 当前选中的组 ID。不在 [sections] 里时按第一个组显示。
  final String? selectedGroupId;

  final ValueChanged<String> onGroupSelected;

  /// 打开某个夹的内容页。
  final ValueChanged<String> onOpenFolder;

  /// 长按/右键夹：**由上层弹菜单**，本组件只负责"弹完拿到什么"。
  ///
  /// 回调返回用户选中的动作；返回 null 表示菜单被取消（点外面 / 返回键）。
  /// 为什么是"上层弹、返回动作、这里再执行"：
  ///
  /// - 菜单项的动作（重命名 / 移动 / 复制 / 删除）全部属于页面状态
  ///   （`_runGroupOperation`、快照刷新、SnackBar 的 mounted context），pager
  ///   不 import 数据层，不能自己执行；
  /// - 而「多选」这个动作要改的是 pager **自己的** `_selecting` / `_selected`
  ///   私有状态，页面拿不到。所以把菜单做成一次"询问"：pager `await` 上层
  ///   弹出的菜单，拿到 [FolderMenuAction.multiSelect] 就自己
  ///   `_enterSelection`，其余动作原样交给 [onFolderMenuAction] 执行。
  ///
  /// 返回 null 表示本组件不提供服务（不挂菜单入口），普通态长按退回
  /// [FavoriteGroupFolderTile.onLongPress] 的选择语义。
  final Future<FolderMenuAction?> Function(
      String folderName, Offset globalPosition)? onFolderMenu;

  /// 菜单里除「多选」以外的动作：由上层执行（移动 / 复制 / 删除 / 重命名…）。
  ///
  /// 只有 [onFolderMenu] 返回了动作才会被调用，因此上层不必再处理"取消"。
  /// 返回 Future 是为了让本组件能 `await` 到执行结束（结构操作是异步的），
  /// 而不是丢一个没人等的 Future。
  final Future<void> Function(FolderMenuAction action, String folderName)?
      onFolderMenuAction;

  /// 当前组内新建收藏夹（新夹的组归属 = 当前组）。
  final ValueChanged<String>? onCreateFolder;

  /// 批量「移动到」：参数是选中的夹名列表（目标组由上层弹选择器）。
  final ValueChanged<List<String>>? onMoveFolders;

  /// 批量「复制到」：同上；新夹名与 opId 由数据层生成，UI 不自造副本。
  final ValueChanged<List<String>>? onCopyFolders;

  /// 就地选目标后的「移动到」：`(夹名列表, 目标组 id, 原分组 id)`。
  ///
  /// 与 [onMoveFolders] 的区别：目标组已经由用户在分组栏就地选好，不需要
  /// 再弹浮层。两者并存是为了让旧调用点保持可编译（可逐步迁移）。
  final void Function(
          List<String> folders, String targetGroupId, String? originGroupId)?
      onMoveFoldersTo;

  /// 就地选目标后的「复制到」，语义同上。
  final void Function(
          List<String> folders, String targetGroupId, String? originGroupId)?
      onCopyFoldersTo;

  /// 批量删除收藏夹（会二次确认）。
  final ValueChanged<List<String>>? onDeleteFolders;

  /// 页面请求**退出多选**（系统返回键在收藏页拦下"退多选"这一层时用）。
  ///
  /// 为什么必须由 pager 暴露：`_selecting` / `_selected` / `_pickingAction` 都是
  /// pager 的私有状态。页面若自己把 `_groupFlowSelecting` 置 false，pager 的
  /// 多选栏还在、夹还高亮 —— 两份状态立刻不一致。所以这里给的是
  /// "**请你自己退回不选**"的请求，`State` 侧收到就调 `_clearSelection()`。
  ///
  /// 由 [PagerSelectionController] 对象承载而不是 `ValueChanged`：页面要能在
  /// 返回键回调里**命令**它（`requestExit()`），而不是等它回调。
  final PagerSelectionController? selectionController;

  /// 多选栏**真实高度**变化时的上报（由 `_buildAnimatedSelectionBar` 内部的
  /// `AnimatedSize` 战后量得）。
  ///
  /// ## 为什么需要（227）
  ///
  /// 多选栏高度现在由**内容真实尺寸**决定（`AnimatedSize` 自动测量，见
  /// `_buildAnimatedSelectionBar` 的注释），宿主无法预先算准 —— 历史的手算
  /// `_groupSelectionBarHeight` 曾算出 110 dp 而实际只有 ~52 dp。
  ///
  /// 而宿主（收藏页）也要知道这个高度：它的 `_buildGroupFlow` 需要给整段一个
  /// 确定高度（pager 内部有两处 `Expanded`，高度无界会直接抛错）。所以由
  /// pager 在**稳态**（动画结束、真实尺寸确定）时上报，宿主据此更新高度算式。
  ///
  /// 只在收起态（高度 0）与展开稳态时上报，动画中间帧不上报：宿主的高度用来
  /// 决定整段多高，跟着中间帧抖动会让整页滚动条跳动。
  final ValueChanged<double>? onSelectionBarHeightChanged;

  /// 进入/退出多选态（上层用来收起其它浮层，或做返回键拦截）。
  final ValueChanged<bool>? onEnterSelectionChanged;

  /// 页签条右端的固定入口（组管理）。
  ///
  /// **收藏页已不再传它**：那个 `Icons.tune`「分组管理」按钮已按用户要求删除，
  /// 组管理改走 [onGroupLongPress]（长按页签弹针对该组的菜单）。参数保留是因为
  /// 预览出图与页签条几何断言仍在用它。
  final Widget? manageEntry;

  /// 长按某个组页签：`(groupId, 长按落点的全局坐标)`，由上层弹**针对该组**的菜单。
  ///
  /// 本组件不弹菜单：菜单项（重命名／组内排序／删除…）全部要改页面状态
  /// （`_runGroupOperation`、快照刷新、SnackBar 的 mounted context），而本组件
  /// 不 import 数据层。这里只把"用户长按了哪个组、按在哪儿"如实上报，与
  /// [onFolderMenu] 的"上层弹、本层接住"同一套分工。
  ///
  /// ⚠️ 收藏页里**长按是唯一的组管理入口**（页签条右端按钮已删除），上层必须接。
  final void Function(String groupId, Offset globalPosition)? onGroupLongPress;

  /// 结构操作进行中：禁止再发起同类操作，但不阻塞浏览。
  final bool structureBusy;

  /// 首次读取组快照中。
  final bool loading;

  /// 读取失败的原因；非 null 时显示重试。
  final String? loadIssue;

  final VoidCallback? onRetry;

  @override
  State<FavoriteGroupPager> createState() => _FavoriteGroupPagerState();
}

class _FavoriteGroupPagerState extends State<FavoriteGroupPager> {
  PageController? _controller;

  /// 交给 [PagerSelectionController] 的处理器（存字段而不是每次 tear-off：
  /// `identical` 判据要用它，方法 tear-off 不保证同一对象）。
  late final VoidCallback _exitSelectionHandler = _handleExitSelection;

  /// 当前多选集合；切换组时清空（跨组多选没有明确语义）。
  /// 选目标态下横滑只是查看别的组，不清这里（见 `_handlePageChanged`）。
  final _selected = <String>{};
  bool _selecting = false;

  /// 就地选目标态：正在执行的动作（移动 / 复制）；null = 不在选目标态。
  ///
  /// 多选栏点「移动 / 复制」不再弹浮层（`showFavoriteGroupTargetPicker`），
  /// 而是把分组栏切成 pick 模式就地选——见设计稿 `pick-target`（呼吸提示
  /// "这里都能点"）。执行完或取消都回到普通多选态。
  _PickAction? _pickingAction;

  /// 选目标态下已选的目标组 id；null = 还没选（分组栏此时呼吸中）。
  String? _targetGroupId;

  /// 进入选目标态时所在的组（移动/复制的来源组）。
  ///
  /// 选目标态允许横滑/点页签切换**当前浏览组**（`widget.selectedGroupId`
  /// 会跟着变），但来源组必须固定在这里：确认时的 origin、「原组不可作
  /// 目标」和页签条的 `pickOriginId` 都以它为准，不能用当前浏览组。
  String? _pickOriginGroupId;

  /// 上一个 `TickerMode` 值。由启用变禁用 = 页面被主 tab 保活切换隐藏或
  /// 被其它路由盖住：此时取消尚未确认的选目标操作（见 `didChangeDependencies`）。
  bool _tickerModeWasEnabled = true;

  /// 组顺序快照，用来判断 pager 是否需要重建（顺序/身份变了才重建）。
  List<String> _sectionOrder = const [];

  @override
  void initState() {
    super.initState();
    _sectionOrder = [for (final s in widget.sections) s.groupId];
    _controller = _newController();
    widget.selectionController?._attach(_exitSelectionHandler);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    final wasEnabled = _tickerModeWasEnabled;
    _tickerModeWasEnabled = enabled;
    if (wasEnabled && !enabled && _pickingAction != null) {
      // 隐藏发生在 build/布局阶段，不能同步 setState；下一帧取消选目标，
      // 只回到普通多选（保留选中），下次回到收藏页不会再停在选目标态。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _pickingAction != null) _cancelPick();
      });
    }
  }

  @override
  void didUpdateWidget(covariant FavoriteGroupPager oldWidget) {
    super.didUpdateWidget(oldWidget);
    final order = [for (final s in widget.sections) s.groupId];
    final orderChanged = !_sameOrder(_sectionOrder, order);
    if (orderChanged) {
      _sectionOrder = order;
      // 顺序变了：旧 controller 的页码没有意义，重建并把新选中组的页放进去。
      final previous = _controller;
      _controller = _newController();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        previous?.dispose();
      });
      // 选中的组可能已经不在了（被删），把多选连同选择一起收回。
      if ((oldWidget.selectedGroupId != widget.selectedGroupId ||
              !order.contains(widget.selectedGroupId)) &&
          (_pickingAction == null ||
              !order.contains(_pickOriginGroupId ?? widget.selectedGroupId))) {
        // 选目标态下换组只是浏览，不能把选目标和来源组一起清掉；只有来源组
        // 已不在列表时才退回普通多选。
        _clearSelection();
      }
      return;
    }
    if (oldWidget.selectedGroupId != widget.selectedGroupId) {
      _jumpToSelected();
      // 选目标态下的选中组变化来自横滑/外部切组（浏览），保留选目标状态。
      if (_pickingAction == null) _clearSelection();
    }
  }

  @override
  void dispose() {
    widget.selectionController?._detach(_exitSelectionHandler);
    _controller?.dispose();
    super.dispose();
  }

  static bool _sameOrder(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  int _indexOf(String? groupId) {
    final index =
        widget.sections.indexWhere((section) => section.groupId == groupId);
    return index < 0 ? 0 : index;
  }

  // 页码只在这一版分组顺序中有效。恢复时以选中的 groupId 为准。
  PageController _newController() => PageController(
        initialPage: _indexOf(widget.selectedGroupId),
        keepPage: false,
      );

  FavoriteGroupSection? get _currentSection {
    final sections = widget.sections;
    if (sections.isEmpty) return null;
    final index = _indexOf(widget.selectedGroupId);
    return sections[index];
  }

  /// 把内容区切到 [FavoriteGroupPager.selectedGroupId] 对应的页。
  ///
  /// ## 为什么是 `jumpToPage`（无动画）而不是 `animateToPage`
  ///
  /// 用户 223 定稿：**「如果是这里的话（内容区/空态那块），那就不必了，我只要
  /// 切分组的指示器还有蓝色展开的过渡动画而已，这个就不用了」**。
  ///
  /// 所以点击页签后内容**直接跳**到目标组，不做滑页；`reduceMotion` 分支与
  /// 常规路径合并成同一条（都是 `jumpToPage`），不再需要"减弱动画时降级"的
  /// 两套写法。
  ///
  /// 保留的部分：
  /// - **横滑切组**（用户手指在内容区左右拖动）是 `PageView` 自带的物理滚动，
  ///   与本方法无关，**不要**因此把 `PageView` 改成
  ///   `NeverScrollableScrollPhysics`；
  /// - 「切组」的过渡感由**指示器**（1200ms，见
  ///   `FavoriteGroupTabStrip.indicatorSlideDuration`）承担；
  /// - 蓝色多选栏的高度展开另有 1200ms（`_kSelectionBarDuration`）。
  ///
  /// 顺带解决了 `animateToPage` + 过冲曲线的老问题：过冲会让 `page` 在中间帧
  /// 跨过目标（实测 0 → 1.497 → 2.0），既多报一次 `onPageChanged`、又会露出
  /// 相邻组。`jumpToPage` 一次性落到整数页，不存在这个问题。
  void _jumpToSelected() {
    final controller = _controller;
    if (controller == null || !controller.hasClients) return;
    final target = _indexOf(widget.selectedGroupId);
    if (controller.page?.round() == target) return;
    controller.jumpToPage(target);
  }

  void _handlePageChanged(int page) {
    final sections = widget.sections;
    if (page < 0 || page >= sections.length) return;
    final groupId = sections[page].groupId;
    if (groupId == widget.selectedGroupId) return;
    // 滑动是"用户明确换了组"：先清多选再上报，避免把 A 组的选择带到 B 组。
    // 选目标态例外：滑动只是查看别的分组，保留选择/底栏/目标，来源组固定为
    // 进入 pick 时的 `_pickOriginGroupId`。
    if (_pickingAction == null) _clearSelection();
    widget.onGroupSelected(groupId);
  }

  /// 页面（系统返回键）请求退出已进入的多选流程。
  ///
  /// 选目标态下先当作「取消本次移动/复制」：只退出选目标回普通多选并保留
  /// 选中（与底栏 ✕ 一致）；再请求一次才清多选。
  void _handleExitSelection() {
    if (_pickingAction != null) {
      _cancelPick();
      return;
    }
    _clearSelection();
  }

  void _clearSelection() {
    if (!_selecting && _selected.isEmpty && _pickingAction == null) return;
    setState(() {
      _selected.clear();
      _selecting = false;
      _pickingAction = null;
      _targetGroupId = null;
      _pickOriginGroupId = null;
    });
    widget.onEnterSelectionChanged?.call(false);
  }

  void _toggleSelected(String folderName) {
    setState(() {
      if (_selected.contains(folderName)) {
        _selected.remove(folderName);
      } else {
        _selected.add(folderName);
      }
      if (_selected.isEmpty) _selecting = false;
    });
    widget.onEnterSelectionChanged?.call(_selecting);
  }

  void _enterSelection(String folderName) {
    setState(() {
      _selecting = true;
      _selected
        ..clear()
        ..add(folderName);
    });
    widget.onEnterSelectionChanged?.call(true);
  }

  Widget _buildEmptySection(FavoriteGroupSection section) {
    final hasElsewhere = widget.sections.any(
      (other) => other.groupId != section.groupId && other.folders.isNotEmpty,
    );
    return FavoriteGroupEmptyState(
      hasAnyFolderElsewhere: hasElsewhere,
      onCreateFolder: () {
        final create = widget.onCreateFolder;
        if (create == null) return;
        create(section.groupId);
      },
      onMoveFolder: () {
        final move = widget.onMoveFolders;
        if (move == null) return;
        // 空组里"移入"没有勾选任何夹：交给上层弹"从哪些组选"。
        move(const []);
      },
    );
  }

  Widget _buildSectionGrid(FavoriteGroupSection section) {
    if (section.folders.isEmpty) {
      return _buildEmptySection(section);
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        // 夹卡片是 320 dp 封顶的横条：手机一列、平板两列以上。
        final columns = (constraints.maxWidth / 340).ceil().clamp(1, 4);
        return GridView.builder(
          // 整页滚动后夹网格不再各自记忆偏移：换组回来落在组顶部。
          // 不要再加回 PageStorageKey —— 网格虽然仍是 Scrollable（shrinkWrap
          // 只是让它在给定高度内排完全部行），但它的偏移没有独立的展示意义。
          shrinkWrap: true,
          // 滚动交回外层整页的 `CustomScrollView`：网格被动长高、不接受拖拽。
          // 注意 `NeverScrollableScrollPhysics` 只禁手势，`maxScrollExtent` 仍会
          // 按内容算出来（测试别拿它当 0 断言，要断就断 physics 类型）。
          physics: const NeverScrollableScrollPhysics(),
          // 下边距从 96 收到 16：抽屉底部不再需要给"整页浮层"留白，
          // 夹网格是流的最后一段，留白由调用方的流内间距负责。
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            // 行高随字号长高：写死 48 时 2 倍字号下夹名一行就有 ~45 dp，
            // 加上下内边距会被裁切。下限 48 与字号抬升都由
            // `FavoriteGroupFolderTile.heightFor` 给出。
            mainAxisExtent: FavoriteGroupFolderTile.heightFor(context),
          ),
          itemCount: section.folders.length,
          itemBuilder: (context, index) {
            final folder = section.folders[index];
            final selected = _selected.contains(folder.folderName);
            return FavoriteGroupFolderTile(
              key: ValueKey<String>(
                  'folder:${section.groupId}:${folder.folderName}'),
              folderName: folder.folderName,
              count: folder.count,
              selected: selected,
              selecting: _selecting,
              busy: widget.structureBusy,
              onTap: () {
                // 选目标态：夹列表只作为"要移走/复制什么"的参考，不允许再改
                // 选中集合（否则用户会以为自己改的是目标，实际改了源集合）。
                if (_pickingAction != null) return;
                if (_selecting) {
                  _toggleSelected(folder.folderName);
                } else {
                  widget.onOpenFolder(folder.folderName);
                }
              },
              // 多选态下长按仍是"切换选中"（位置参数被忽略，语义更直接）。
              // 没有菜单可弹的宿主（预览 / 只关心选择的调用方）普通态长按也走
              // 这里：那时它就是"进入多选"，与改动前一致。
              onLongPress: () => _selecting
                  ? _toggleSelected(folder.folderName)
                  : _enterSelection(folder.folderName),
              // 多选态下**不挂菜单**：那时长按只切换选中，不该再弹菜单。
              onMenu: (_selecting || widget.onFolderMenu == null)
                  ? null
                  : (position) =>
                      _handleFolderMenu(folder.folderName, position),
            );
          },
        );
      },
    );
  }

  /// 弹出该夹菜单，并接住菜单结果里**只有本组件能做**的那一项。
  ///
  /// 数据流见 [FavoriteGroupPager.onFolderMenu] 的注释：上层负责弹菜单与执行
  /// 结构动作，本方法只把「多选」翻译成自己的私有状态（[_enterSelection]），
  /// 其余动作原样回传给上层。
  Future<void> _handleFolderMenu(
    String folderName,
    Offset position,
  ) async {
    final open = widget.onFolderMenu;
    if (open == null) return;
    final action = await open(folderName, position);
    if (!mounted || action == null) return;
    switch (action) {
      case FolderMenuAction.multiSelect:
        // 「多选」：进多选并且把长按的夹选上。
        _enterSelection(folderName);
        return;
      case FolderMenuAction.move:
      case FolderMenuAction.copy:
        // 「移动到分组 / 复制到分组」：**就地选目标**，不弹底部选择器。
        // 用户原话：「这个分组的移动和复制触发的是底部的选择器，而不是直接
        // 使用那个会呼吸的分组栏」。做法就是把分组栏切到 pick 模式
        // （呼吸 → 点一个组 → 目标实心 / 原分组半亮 → 「确定」），
        // 同时把这个夹预选成"要搬的东西"，用户接着只需点目标组。
        //
        // 单夹与多选的差别只在"选中集合里有几个"：两者都走同一条
        // `_enterPick` → `_confirmPick` → `onMoveFoldersTo` / `onCopyFoldersTo`，
        // 不另写一套执行/提示逻辑。
        _enterSelection(folderName);
        _enterPick(action == FolderMenuAction.move
            ? _PickAction.move
            : _PickAction.copy);
        return;
      case FolderMenuAction.rename:
      case FolderMenuAction.updateCards:
      case FolderMenuAction.delete:
        // 其余动作属于页面状态（快照刷新 / 结构提交 / SnackBar），交给上层。
        await widget.onFolderMenuAction?.call(action, folderName);
        return;
    }
  }

  /// 多选栏：左「退出 + 已选择 N 个收藏夹」，右「移动 / 复制 / 删除」。
  ///
  /// 排布规则（用户明确口径）：
  /// - 外层 `Wrap`：放得下时「左标题右按钮」同排，放不下时**整组**动作落到下一行；
  /// - 内层 `Row`：三个动作**永远同排**，绝不在它们之间折行。
  ///
  /// **不能用整栏定高 `Row`**：2 倍字号下三段文字按钮的固有宽度之和加上标题会超过
  /// 320 dp，`Row` 会抛 `RenderFlex overflowed`（`test/local_favorite_groups_ui_test.dart`
  /// 的「320 dp + 2.0 大字号」用例实测过）。
  ///
  /// 动作按钮是**纯文字**（无图标），与设计稿 `multi-select` 屏一致：带图标时每枚
  /// 约 100 dp，390 宽 1 倍字号下也会无谓折行。
  ///
  /// `SizedBox(width: double.infinity)` 是必需的：`Wrap` 自身宽度只等于最长 run，
  /// 不撑满会让 `Material` 的背景色只盖住半条栏。
  /// 蓝色多选栏的**高度动画外壳**（226 ③ → 227 改正）。
  ///
  /// ## 为什么是 `AnimatedSize`（而不是手算高度的 `AnimatedContainer`）
  ///
  /// 226 曾用 `AnimatedContainer(height: _selecting ? 手算值 : 0)`，真机上出现
  /// 两个问题，根因都在"手算"与"换 widget 类型"：
  ///
  /// 1. **变高**：手算值来自收藏页的 `_groupSelectionBarHeight`（按字宽/行高 +
  ///    内边距 + 余量拼出来的），真机截图约 110 dp，而 `Wrap` 真实布局只有
  ///    ~52-56 dp。之前高度由真实 `Wrap` 自然撑开所以看不出来，一旦把它当
  ///    **实际高度**用，偏差就暴露成"蓝条变高了"。
  /// 2. **依旧跳变**：旧实现有两个分支——`selectionBarHeight == null` 时返回
  ///    `SizedBox.shrink()`，非 null 时返回 `AnimatedContainer`。进入多选的那一帧
  ///    `_groupFlowSelecting` 还是 false ⇒ 拿到 `SizedBox`；下一帧才换成
  ///    `AnimatedContainer` ⇒ **widget 类型变了**、Flutter 销毁旧子树重建 ⇒
  ///    新 `AnimatedContainer` 没有"旧值 0"可插值，第一帧就直接是目标高度。
  ///
  /// `AnimatedSize` 同时解决两者：
  ///
  /// - 高度由**子级真实尺寸**驱动（自动测量），永远等于 `Wrap` 的实际布局高度；
  /// - 内置 `ClipRect`（默认 `Clip.hardEdge`）⇒ 内容随高度**逐渐露出**；
  /// - 结构**始终是同一个 `AnimatedSize`**（内部只切换子级内容），不会因为
  ///   `_selecting` 变化换掉外壳类型 ⇒ 状态不丢、有旧值可插值。
  ///
  /// ⚠️ 不要再加"返回不同类型 widget"的分支：那正是 226 跳变的原因。
  Widget _buildAnimatedSelectionBar(FavoriteGroupSection section) {
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return AnimatedSize(
      duration: reduceMotion
          ? Duration.zero
          : FavoriteGroupTabStrip.selectionBarDuration,
      curve: FavoriteGroupTabStrip.selectionBarCurve,
      // 从顶部长出：内容顶部对齐，多出来的部分被裁在下方。
      alignment: Alignment.topCenter,
      // 宽度必须撑满：否则 `AnimatedSize` 会按内容收缩，蓝条背景只盖住半条。
      child: SizedBox(
        width: double.infinity,
        // 收起态给一个**零高占位**（不是 `SizedBox.shrink()` 那种 0×0、也不是
        // 换掉外层）：`AnimatedSize` 会把它从 0 高平滑长到内容的真实高度。
        child: _selecting
            ? _MeasuredSelectionBar(
                onHeight: _reportSelectionBarHeight,
                child: _buildSelectionBar(section),
              )
            : const SizedBox(height: 0),
      ),
    );
  }

  /// 把 [AnimatedSize] 量到的**真实高度**上报给宿主（见
  /// [FavoriteGroupPager.onSelectionBarHeightChanged]）。
  ///
  /// 只在数值**真的变了**时上报（避免每帧 setState 抖动），并且只在**稳态**
  /// 上报：多选栏内容的真实高度与动画进度无关，[LayoutBuilder] 每次布局都会
  /// 拿到同一组约束，所以"变了才报"天然等价于"稳态才报"。
  void _reportSelectionBarHeight(double height) {
    final rounded = height.roundToDouble();
    if (rounded == _reportedSelectionBarHeight) return;
    _reportedSelectionBarHeight = rounded;
    final callback = widget.onSelectionBarHeightChanged;
    if (callback == null) return;
    // 布局阶段不能直接 setState（宿主的 setState 会在这里被调用）：
    // 推迟到本帧结束。
    WidgetsBinding.instance.addPostFrameCallback((_) => callback(rounded));
  }

  /// 上一次上报的多选栏真实高度（去重用）。
  double? _reportedSelectionBarHeight;

  /// 多选栏的**内容**（不含高度决定）。
  ///
  /// ⚠️ 这里**不再**在 `!_selecting` 时提前返回 `SizedBox.shrink()`：
  /// 高度过渡由 [_buildAnimatedSelectionBar] 的 `AnimatedContainer` 负责，
  /// 提前返回会让子树在某几帧里换掉，动画没有可插值的中间态、也拿不到内容
  /// 高度。本方法只负责"选中态下长什么样"。
  Widget _buildSelectionBar(FavoriteGroupSection section) {
    // 选目标态：多选栏整体换成「✕ ＋ 点上方分组选择目标 ＋ 确定」。
    // 夹列表保持可看但不可点选中（见 `_enterPick` 时对 build 的处理），
    // 避免"挑目标时又改了选中集合"这种误操作。
    if (_pickingAction != null) return _buildPickBar();
    final count = _selected.length;
    final names = _selected.toList(growable: false);
    // 左半段（✕ + 计数）与右半段（三个动作）分开构造，两种排布共用。
    final leading = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          tooltip: '退出多选',
          onPressed: _clearSelection,
          icon: const Icon(Icons.close),
        ),
        // 计数可省略但绝不可撑破一行：字号再大也只占本行的剩余宽度。
        Flexible(
          child: Text(
            '已选择 $count 个收藏夹',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
    // 动作区用**纯文字**按钮（无图标）：设计稿 `multi-select` 屏就是三个纯文字
    // 动作，带图标时每个约 100 dp，390 宽 1 倍字号下也放不进一行。
    final actions = [
      _SelectionAction(
        label: '移动',
        enabled: count > 0 && !widget.structureBusy,
        onTap: () => _enterPick(_PickAction.move),
      ),
      _SelectionAction(
        label: '复制',
        enabled: count > 0 && !widget.structureBusy,
        onTap: () => _enterPick(_PickAction.copy),
      ),
      _SelectionAction(
        label: '删除',
        enabled: count > 0 &&
            !widget.structureBusy &&
            widget.onDeleteFolders != null,
        onTap: () => widget.onDeleteFolders!(names),
      ),
    ];
    return Material(
      color: Theme.of(context).colorScheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.only(right: 8, top: 4, bottom: 4),
        child: SizedBox(
          width: double.infinity,
          // 外层 `Wrap`：放得下时「左标题右按钮」同排，放不下时**整组**动作落到
          // 下一行；内层 `Row`：三个动作**永远同排**，绝不在它们之间折行
          // （用户明确要求）。不加 `LayoutBuilder` 分流、不写死整栏定高 `Row`。
          child: Wrap(
            // 单行时标题贴左、动作贴右；整组换行后按起始边对齐。
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            runSpacing: 4,
            children: [
              leading,
              // 三个动作永远同排：`mainAxisSize.min` 让它只占自身宽度，
              // 外层 `Wrap` 才能把整组一起换到下一行（而不是在它们之间折行）。
              // 每枚按钮仍是完整 `TextButton`，44 dp 最小高度与内边距都不动。
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < actions.length; i++) ...[
                    if (i > 0) const SizedBox(width: 4),
                    actions[i],
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 进入就地选目标态：分组栏切 pick 模式（呼吸提示"这里都能点"）。
  ///
  /// 目标初值为 null —— 用户必须自己点一个组，避免"默认就落在某个组"的误操作；
  /// 「确定」在未选时禁用。
  void _enterPick(_PickAction action) {
    if (_selected.isEmpty || widget.structureBusy) return;
    setState(() {
      _pickingAction = action;
      _targetGroupId = null;
      // 来源组在进入 pick 时定格；之后横滑浏览别的组不改它。
      _pickOriginGroupId = widget.selectedGroupId;
    });
  }

  /// 取消选目标：回到普通多选态，选中集合保持不变。
  void _cancelPick() {
    setState(() {
      _pickingAction = null;
      _targetGroupId = null;
      _pickOriginGroupId = null;
    });
  }

  /// 确认选目标：执行移动 / 复制，退出多选。
  ///
  /// 数据层调用交给上层——pager 只管界面状态、页面管数据（分层不破）。
  Future<void> _confirmPick() async {
    final action = _pickingAction;
    final target = _targetGroupId;
    if (action == null || target == null) return;
    // 来源组固定为进入 pick 时的组；当前浏览组可能已被横滑换走。
    final origin = _pickOriginGroupId ?? widget.selectedGroupId;
    // 原分组不可作为目标（与 `canConfirm` 同一判据，兜住绕过按钮的调用）。
    if (target == origin) return;
    final names = _selected.toList(growable: false);
    setState(() {
      _pickingAction = null;
      _targetGroupId = null;
      _pickOriginGroupId = null;
      _selecting = false;
      _selected.clear();
    });
    widget.onEnterSelectionChanged?.call(false);
    switch (action) {
      case _PickAction.move:
        widget.onMoveFoldersTo?.call(names, target, origin);
      case _PickAction.copy:
        widget.onCopyFoldersTo?.call(names, target, origin);
    }
  }

  /// 选目标态的底栏：✕ ＋ 提示 + 确定。
  ///
  /// 与多选栏同一槽位，所以网格高度不变；内部沿用 `Wrap` 的既有防溢出处理。
  Widget _buildPickBar() {
    final scheme = Theme.of(context).colorScheme;
    final action = _pickingAction!;
    // 目标必须是**来源组以外**的组：`onSelected` 里已经不会把来源组设成目标，
    // 这里再判一次是防御（外部若直接改状态也提交不出去）。
    final origin = _pickOriginGroupId ?? widget.selectedGroupId;
    final canConfirm = _targetGroupId != null &&
        _targetGroupId != origin &&
        !widget.structureBusy;
    return Material(
      color: scheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.only(right: 8, top: 4, bottom: 4),
        child: SizedBox(
          width: double.infinity,
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            runSpacing: 4,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: '取消${action.verb}',
                    onPressed: _cancelPick,
                    icon: const Icon(Icons.close),
                  ),
                  const Flexible(
                    child: Text(
                      '点上方分组选择目标',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              FilledButton(
                onPressed: canConfirm ? _confirmPick : null,
                child: Text(action.verb),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBody() {
    final issue = widget.loadIssue;
    if (issue != null) {
      // 承载区可能只有几十 dp（调用方按内容算高度，失败态常是**瞬态帧**，
      // 高度还停在上一态的值）：48 图标 + 两处 12 间距 + 文案 + 按钮 ≈ 140 dp。
      //
      // 证据（不是推断）：
      // - 164 用 `FlutterError.onError` 在抛出瞬间遍历，拿到创建链
      //   `Column ← Center ← Expanded ← Column ← FavoriteGroupPager`，且
      //   `constraints 0<=h<=88`、`size Size(219, 88)`、`mainAxisSize: min`；
      // - 单变量 A/B：本文件 `4A2924D4`(570L) → `DB3D4D89`(582L) **只加了这层
      //   滚动**，`main_favorites_page.dart` 两次完全相同（`B2749B76`）：
      //   161c 有 52px → 165c 归零、该用例转绿。
      // 见 `build/06-validation/164-overflow-catch.log`、`165c-test-groups-ui.log`。
      //
      // 与空态分支（`FavoriteGroupEmptyState`，`Center > SingleChildScrollView`）
      // **同一处理**：这里也套一层滚动兜底，空间够时看起来完全不变，
      // 不够时退化成可滚，而不是红色溢出条纹。不裁切、不缩字号。
      //
      // 注意：内层 `Padding(horizontal: 24)` 保留，**滚动层不再加 padding**，
      // 否则左右会变成双倍缩进（48）。
      return Center(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, size: 48),
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Text(issue, textAlign: TextAlign.center),
              ),
              const SizedBox(height: 12),
              if (widget.onRetry != null)
                FilledButton.icon(
                  onPressed: widget.onRetry,
                  icon: const Icon(Icons.refresh),
                  label: const Text('重试'),
                ),
            ],
          ),
        ),
      );
    }
    if (widget.loading) {
      return const Center(child: CircularProgressIndicator());
    }
    final sections = widget.sections;
    if (sections.isEmpty) {
      return Center(
        child: TextButton.icon(
          onPressed: widget.onRetry,
          icon: const Icon(Icons.refresh),
          label: const Text('重新读取收藏分组'),
        ),
      );
    }
    final controller = _controller!;
    final current = _currentSection;
    return Column(
      children: [
        if (current != null) _buildAnimatedSelectionBar(current),
        Expanded(
          child: PageView.builder(
            // 仅切换 controller 会沿用旧 ScrollPosition，导致新组页签下仍是旧组。
            key: ObjectKey(controller),
            controller: controller,
            // 滑动即切组：与点击页签走同一个 onGroupSelected。
            onPageChanged: _handlePageChanged,
            itemCount: sections.length,
            itemBuilder: (context, index) => _buildSectionGrid(sections[index]),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final tabs = [for (final section in widget.sections) section.toTab()];
    return Column(
      children: [
        FavoriteGroupTabStrip(
          groups: tabs,
          // 选目标态时页签表示"能放到哪个组"，不表示"正在看哪个组"；
          // 但 selectedGroupId 仍传当前组，供 `pickOriginId` 兜底与常规态使用。
          selectedGroupId: widget.selectedGroupId,
          pickMode: _pickingAction != null,
          pickTargetId: _targetGroupId,
          // 原分组 = 进入选目标态时所在的组；横滑查看别的组后保持不变。
          pickOriginId: _pickOriginGroupId ?? widget.selectedGroupId,
          onSelected: (groupId) {
            // 选目标态：点组 = 定目标，不切组、不清多选。
            if (_pickingAction != null) {
              // 来源组**不能**当目标：把夹移动/复制到它
              // 已经所在的组是无意义的结构提交（白走一次 prepare/commit）。
              // 点它按"没选目标"处理，比置灰简单，也不会误操作。
              final origin = _pickOriginGroupId ?? widget.selectedGroupId;
              setState(() {
                // 再点同一个组 = 取消选目标（点一下选中、再点一下取消）。
                _targetGroupId =
                    (groupId == origin || _targetGroupId == groupId)
                        ? null
                        : groupId;
              });
              return;
            }
            if (groupId == widget.selectedGroupId) return;
            _clearSelection();
            widget.onGroupSelected(groupId);
          },
          // 长按页签 = 弹出针对该组的菜单（收藏页里这是**唯一**的组管理入口）。
          // 选目标态下不挂：那时长按没有意义，点一下就是"定目标"。
          onLongPressGroup: _pickingAction != null
              ? null
              : (group, position) =>
                  widget.onGroupLongPress?.call(group.groupId, position),
          trailing: widget.manageEntry,
        ),
        Expanded(child: _buildBody()),
      ],
    );
  }
}

/// 量出子级**真实高度**并上报的透明包装（配合 `AnimatedSize` 用）。
///
/// 为什么不直接用 `LayoutBuilder`：`LayoutBuilder` 拿到的是**父级给的约束**，
/// 而蓝条内容高度是自适应的 —— 约束里的 `maxHeight` 只是上界，不等于真实高度，
/// 用它上报会把上界当真实值（226 的"蓝条变高"就是这类错误的另一形态）。
///
/// 所以本组件在**布局完成后**读自己的 `RenderBox.size.height`：首帧与每次尺寸
/// 变化（换行、字号、文案变长）都能读到真实值。只在数值变化时向外上报，
/// 由调用方去重，不会形成 setState 抖动。
class _MeasuredSelectionBar extends StatefulWidget {
  const _MeasuredSelectionBar({required this.onHeight, required this.child});

  final ValueChanged<double> onHeight;
  final Widget child;

  @override
  State<_MeasuredSelectionBar> createState() => _MeasuredSelectionBarState();
}

class _MeasuredSelectionBarState extends State<_MeasuredSelectionBar> {
  final GlobalKey _key = GlobalKey();

  void _measure() {
    final box = _key.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    widget.onHeight(box.size.height);
  }

  @override
  Widget build(BuildContext context) {
    // 每帧布局后量一次：高度变化（换行、字号、字数）都能跟上。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _measure();
    });
    return SizedBox(key: _key, width: double.infinity, child: widget.child);
  }
}

/// 多选栏里的一个动作：**纯文字**按钮（无图标），禁用时降低强调。
///
/// 为什么没有图标：设计稿 `multi-select` 屏的三个动作就是纯文字。带图标时每枚
/// 约 100 dp，390 宽 1 倍字号下也放不进一行，多选栏会无谓地折成两行。
class _SelectionAction extends StatelessWidget {
  const _SelectionAction({
    required this.label,
    required this.enabled,
    required this.onTap,
  });

  final String label;
  final bool enabled;
  final VoidCallback onTap;

  /// 按钮的内边距与最小尺寸——[FavoriteGroupPager] 的阈值测量要按同一套算。
  static const EdgeInsets padding = EdgeInsets.symmetric(horizontal: 8);
  static const double minHeight = 44;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: enabled ? onTap : null,
      style: TextButton.styleFrom(
        // 触控目标下限 44 dp：栏高已随内容自适应，按钮**自己**必须保持至少
        // 44 高，不能靠外层行高隐式满足。宽度由文案 + 左右内边距决定。
        minimumSize: const Size(0, minHeight),
        padding: padding,
        // 桌面平台（含 flutter_test）的 `ThemeData.visualDensity` 默认是
        // `compact`（-2），`effectiveConstraints` 会先给最小高度减 8 —— 44
        // 只剩 36，2 倍字号下按钮实际只有 40 高，44 dp 触控下限被悄悄吃掉。
        // 显式钉成 standard；它横向调整为 0，不影响宽度与换行判断。
        visualDensity: VisualDensity.standard,
      ),
      child: Text(label),
    );
  }
}

/// 卡片样式、长按语义与菜单入口都在 `FavoriteGroupFolderTile` 里维护，
/// 这里不再包一层 GestureDetector —— 两层长按识别器会互相竞争。
