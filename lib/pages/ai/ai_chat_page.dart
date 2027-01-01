import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
// 17号计划步骤 6：Ticker 本体在 scheduler 里，material.dart 只导出
// TickerProvider/SingleTickerProviderStateMixin，不带 Ticker 类本身。
import 'package:flutter/scheduler.dart';
import 'package:flutter/rendering.dart'
    show RenderBox, RenderProxyBox, ScrollDirection;
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:photo_view/photo_view.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/ai_result_cover.dart';
import 'package:picakeep/components/components.dart'
    show AiMainNavBridge, PaneItemEntry;
import 'package:picakeep/components/scrollable_list/scrollable_positioned_list.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart'
    show jsKeyOfSourceKey;
import 'package:picakeep/foundation/ai/ai_attachments.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/balance_client.dart';
import 'package:picakeep/foundation/ai/ai_conversation_store.dart';
import 'package:picakeep/foundation/ai/ai_download_queue.dart';
import 'package:picakeep/foundation/ai/ai_prompt_tags.dart';
import 'package:picakeep/foundation/ai/ai_result_item.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/ai/ai_sources.dart';
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/pixiv_detail_session.dart';
import 'package:picakeep/foundation/state_controller.dart';
import 'package:picakeep/pages/online_comic/pixiv_detail_pager.dart';
import 'package:picakeep/pages/ai/ai_download_list_page.dart';
import 'package:picakeep/pages/ai/ai_item_list_page.dart';
import 'package:picakeep/pages/explore/explore_route_scope.dart';
import 'package:picakeep/pages/online_comic/eh_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/jm_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/nhentai_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/picacg_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/pixiv_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/komiic_comic_page_v2.dart';
import 'package:picakeep/tools/translations.dart';

const _promptTagBoundaryPattern = r'''[\s#，。；、,.!?;！：:（）()\[\]{}<>《》“”"'`~～]''';

/// 15轮03号计划：把新选图合并进待发附件列表（去重、上限 4 张/条，限制单请求
/// base64 体积：4×1.5MB≈8MB）。返回 true 表示有图因超限被丢弃（调用方据此
/// 提示）。抽成纯函数以便自动化验收（验收标准 11 的「待发行最多 4 张」）。
@visibleForTesting
bool mergePendingAiAttachmentSelection(
  List<String> pending,
  Iterable<String> picked,
) {
  var overflow = false;
  for (final path in picked) {
    if (pending.length >= 4) {
      overflow = true;
      break;
    }
    if (!pending.contains(path)) pending.add(path);
  }
  return overflow;
}

class AiChatPage extends StatefulWidget {
  const AiChatPage({super.key, this.onMessageItemBuiltForTesting});

  @visibleForTesting
  final ValueChanged<int>? onMessageItemBuiltForTesting;

  @override
  State<AiChatPage> createState() => _AiChatPageState();
}

class _AiChatPageState extends State<AiChatPage>
    with
        AutomaticKeepAliveClientMixin,
        TickerProviderStateMixin,
        ExploreRouteRestoreMixin<AiChatPage> {
  // 按会话 id 缓存的输入草稿。AiConversationController.create() 每次都是
  // 全新实例（从磁盘反序列化的静态工厂，无全局单例/注册表复用），
  // 草稿不能挂在 controller 上，只能挂在 State 的类级 static 字段上。
  static final Map<String, String> _draftsByConversationId = {};

  // 12号计划：按会话 id 缓存阅读位置。
  // 与 _draftsByConversationId 同一层级，用 static 保证跨 State 重建存活。
  // 13号计划：语义扩展——deactivate()（切 tab）也写入位置，_loadController() 也读取恢复，
  // 切 tab 回来与页内切会话走同一条"有记忆位置就恢复，无则到底部"路径。
  // 15号计划：值语义从"像素 offset"改为"item index"（消息列表换成
  // ScrollablePositionedList 后按 index 定位才是原生语义，像素 offset 在
  // anchor 视口里是相对当前 positionedIndex 的相对值，跨帧不可复用）。
  // 该表只存在内存里、从不落盘（AiConversationStore 里没有任何滚动位置字段），
  // 因此不存在需要迁移的历史数据；旧 double 值只可能来自开发期热重载，
  // 由 _sanitizeSavedIndex() 统一容错。
  static final Map<String, int> _scrollIndexByConversationId = {};

  @override
  bool get wantKeepAlive => true;

  AiConversationController? _controller;
  int _conversationLoadTicket = 0;
  bool _conversationLoadPending = false;
  String? _pendingConversationId;
  final _scaffoldKey = GlobalKey<ScaffoldState>();

  // 111 号计划 v8 会话侧栏：跟手开合改为自绘层，不再使用 Scaffold.drawer 的
  // 固定 246ms 动画与固定遮罩——v8 定稿的 220ms easeOutCubic、开 32% / 收 24%
  // 栏宽阈值、0.42×reveal 遮罩、抽屉宽 min(312, 0.86×宽) 均无法通过
  // DrawerController 定制。Drawer widget 仍作为侧栏容器保留（语义 + 材质），
  // 开态通过 ModalRoute 的 LocalHistoryEntry 接入系统返回：返回 / Navigator.pop
  // 只移除该条目并关栏，不会离开页面。
  late final AnimationController _drawerController;
  LocalHistoryEntry? _drawerHistoryEntry;

  /// 登记本地历史条目时缓存的宿主路由：dispose 阶段 [ModalRoute.of] 已不可用，
  /// 只能靠这份引用在页面销毁前把条目摘掉，避免残留条目吃掉下一次返回键。
  ModalRoute<dynamic>? _drawerHostRoute;

  /// 关闭侧栏后把焦点还给侧栏按钮（v8 的焦点恢复语义）。
  final FocusNode _drawerButtonFocus = FocusNode();
  bool _restoreDrawerButtonFocus = false;
  late final TextEditingController _inputController;
  late final ScrollController _scrollController;
  late final ScrollController _queuedScrollController;
  final Set<String> _expandedQueuedIds = {};
  PageStorageBucket _messagePageStorage = PageStorageBucket();
  bool _pendingBottomReanchor = false;

  // 113 号计划：展开输入面板（D1/D2/D3/D7）。
  //
  // `_composerExpanded` 是「展开态意图」：从点击展开的那一帧到收起动画结束都
  // 保持 true。收起动画进行中它必须仍为 true，[PopScope.canPop] 才不会提前
  // 放行（D7「动画中重复返回不退页」的实现基础）。
  bool _composerExpanded = false;

  /// 展开瞬间冻结的普通输入区总高度（含外壳与上下留白）。
  ///
  /// 展开期间普通输入区由**等高**占位替代（D1/D4）：不能 `SizedBox.shrink()`，
  /// 否则 Column 少掉整个输入区高度、消息区 Expanded 多出数十像素，视口与锚点
  /// 都会被动。
  double? _composerCollapsedHeight;

  /// 展开瞬间冻结的「队列状态行」高度：展开时队列行移进面板（D2），普通区留
  /// 等高占位，同样是为了让消息区视口保持不变（D4）。
  double? _composerFrozenQueueHeight;

  /// 单一编辑器宿主（D1）：同一个 `TextField` Element 在普通输入区与展开面板
  /// 之间重挂，任何时刻只在一处挂载。
  final GlobalKey _composerFieldHostKey =
      GlobalKey(debugLabel: 'ai-composer-field-host');

  /// 普通输入区整块（横滑层 + 外壳 + 上下留白）的尺寸锚点，展开前测量其高度。
  final GlobalKey _composerAreaKey = GlobalKey(debugLabel: 'ai-composer-area');

  /// 队列状态行的尺寸锚点（展开前测量、展开期间留等高占位）。
  final GlobalKey _composerQueueKey = GlobalKey(debugLabel: 'ai-composer-queue');

  /// 展开面板的进出场动画（D7：800ms `easeOutCubic`，双向从当前位置接续）。
  ///
  /// 用显式控制器而不是隐式 `AnimatedPositioned`/`AnimatedSlide`：面板的
  /// 「揭示高度」由控制器值现算，首次挂载即可从普通输入区高度开始过渡，
  /// 不需要为隐式动画先挂一帧再翻目标值。
  late final AnimationController _composerExpandController;
  late final CurvedAnimation _composerExpandCurve;

  /// 展开面板里队列状态行专用的滚动控制器。
  ///
  /// 收起动画结束那一帧，普通输入区的队列行会先挂回（Column 在面板层之前构建），
  /// 两个 `ListView` 不能同时挂在同一个 `ScrollController` 上。
  final ScrollController _expandedQueuedScrollController = ScrollController();

  // 15号计划：消息列表改用 ScrollablePositionedList。
  // _itemScrollController 负责按 index 跳转（恢复阅读位置、后续索引面板点击跳转），
  // _itemPositionsListener 负责读当前可见 index 区间（保存阅读位置、后续面板高亮）。
  // 注意：fork 版 ScrollablePositionedList 的 scrollController 是必填参数，
  // 仍然复用 _scrollController，"贴底/距底 200dp"这类像素判定继续走它。
  final ItemScrollController _itemScrollController = ItemScrollController();
  final ItemPositionsListener _itemPositionsListener =
      ItemPositionsListener.create();

  /// 当前列表渲染项（build 时重算并暂存，供 pending 落位与后续索引面板复用）。
  /// 不是状态、只是"上一帧渲染快照"，写入不触发 setState。
  List<_DisplayItem> _displayItems = const [];

  /// 列表真实 itemCount：_displayItems.length + 下载确认卡（若有）。
  /// index 语义的所有 clamp 都以它为准，不能用 _displayItems.length。
  int _listItemCount = 0;

  /// 112 号计划：上一次 build 读到的「折叠工具与思考步骤」开关值（设置 192）。
  ///
  /// 设置页改完返回本页时 build 会重跑；折叠会改变 display item 数量 / index
  /// 语义，检测到翻转就要重排滚动锚点（见 [_handleFoldSettingChanged]）。
  /// null 表示还没 build 过（首帧不触发）。
  bool? _lastFoldEnabledInBuild;

  /// 首帧锚点：State 全新创建（切 tab 回来）时由 ScrollablePositionedList 的
  /// initialScrollIndex 直接生效，省掉一次可见的重定位。
  int _initialScrollIndex = 0;

  // 15号计划 Feature 2：消息索引面板。
  // 面板只在长按右边缘后出现，因此条目列表按需构建（_buildIndexEntries），
  // 并用 _cachedIndexEntries + _cachedIndexEntriesKey 做同版本复用——
  // 流式输出期间 _onControllerUpdate 每个 token 都 setState，逐帧重算整表会掉帧。
  bool _indexPanelVisible = false;
  List<_IndexEntry> _cachedIndexEntries = const [];
  String? _cachedIndexEntriesKey;

  /// 17号计划步骤 12：迷你索引条的数据源缓存（用户消息在 _displayItems 里的下标）。
  /// 迷你索引条常驻显示且随滚动重建，必须缓存，详见 _userMessageIndices。
  List<int> _cachedUserIndices = const [];
  String? _cachedUserIndicesKey;

  /// 面板高亮用的当前可见 index 集合。仅在面板可见期间由
  /// _itemPositionsListener 的监听维护（关闭即摘监听，避免高频 setState）。
  Set<int> _visibleIndices = const {};

  // 16号计划：拖选跳转新增字段。
  // _dragHoverIndex：拖动过程中悬停在哪条索引条目上（null=不在拖选中）；
  // _longPressStartGlobal：长按起始点全局坐标，用于把面板顶端对齐到手指位置；
  // _panelContentKey：指向面板内部列表容器的 RenderBox，供坐标换算用；
  // _panelScrollController：面板内部列表滚动控制器，提升到父 State
  //   便于 _indexFromGlobalY 计入滚动偏移，保证拖选高亮与松手跳转完全一致。
  int? _dragHoverIndex;
  Offset? _longPressStartGlobal;
  final GlobalKey _panelContentKey = GlobalKey();
  final ScrollController _panelScrollController = ScrollController();

  /// 17号计划步骤 3：拖选期间最后一次已知的手指全局坐标。
  ///
  /// 与 _longPressStartGlobal 严格分开：后者是**起点**，被面板 top 定位读取
  /// （longPressStartY），覆写它会让面板在拖动过程中跟着手指乱跳。
  /// 边缘自动滚动每 tick 都要用"当前"手指位置重算高亮，所以必须另存一份。
  Offset? _dragCurrentGlobal;

  /// 17号计划步骤 6：边缘自动滚动的 Ticker 与当前速度（px/s，正=向下）。
  ///
  /// 选 Ticker 而不是 Timer.periodic：Ticker 与帧同步（每帧最多推进一次，
  /// 不会在一帧内累计多次 jumpTo），elapsed 单调可差分，且随 State 生命周期回收。
  /// SingleTickerProviderStateMixin 只允许 createTicker 一次，因此这里懒建一次后
  /// 反复 start/stop 复用，不重建。
  Ticker? _edgeScrollTicker;
  double _edgeScrollSpeed = 0;

  /// 上一次 tick 的 elapsed，用于差分出真实 dt（不假设固定帧长）。
  /// 每次 start 后第一次 tick 只用来立基准，不推进滚动。
  Duration? _lastEdgeTickElapsed;

  final LayerLink _promptPanelLink = LayerLink();
  final GlobalKey _promptTagButtonKey = GlobalKey();
  final GlobalKey _pendingTagRowKey = GlobalKey();
  OverlayEntry? _promptPanelEntry;
  bool _resetSourceRestriction = false;

  // 12号计划（方案三）：懒加载列表的 maxScrollExtent 是随 item 逐帧
  // 构建才增长的估算值，单次 postFrame 的 jumpTo 常常落在"当时的假底部"。
  // 用一个 pending 标志把"该滚到哪"记下来，postFrame 与 _onControllerUpdate
  // 都去调 _applyPendingScroll()，落位成功即清标志（否则用户手动往上翻历史
  // 会被后续 controller 更新强制弹回）。
  // 15号计划：贴底仍是像素目标（maxScrollExtent 才是真底部，逐帧收敛照旧），
  // 恢复历史位置改成 index 目标（一次 jumpTo 即精确落位，无需收敛）。
  bool _pendingScrollToBottom = false;
  int? _pendingScrollIndex;
  int _pendingScrollFrames = 0;
  int _pendingScrollWaitFrames = 0;
  double? _lastPendingScrollExtent;
  // Finding 2 修复：防止 postFrame 重复注册——_onControllerUpdate 调
  // _schedulePendingScroll 时若已有一帧在途，不再二次注册，避免同一帧内两次
  // _applyPendingScroll 导致 _pendingScrollFrames/extentSettled 误计。
  bool _pendingScrollScheduled = false;
  bool _followLatest = true;
  bool _userScrollInProgress = false;
  Timer? _followTimer;

  // 111 号计划 v8：消息区顶部浮动标题胶囊（对齐 test/ui_preview/ai_chat/
  // preview.dart 的 `_ConversationTitle`）。
  //
  // 标题没有同步 API——`AiConversationStore.loadIndex()` 是异步的，所以这里只
  // 缓存一份展示用字符串：切会话时用 meta.title 直接写，进页面时异步查索引补。
  // null 表示"当前没有可展示的标题"（新会话 / 索引里查不到），此时整层不渲染。
  String? _conversationTitle;
  bool _showConversationTitle = true;

  /// 浮动标题显隐的累计滚动距离，**符号与 `ScrollUpdateNotification.scrollDelta`
  /// 同向**（内容向上滚为正、向下滚回历史为负）。
  ///
  /// 和 v8 预览的 `_chromeScrollDistance` 是同一个累计器，只是预览累计的是手指
  /// 位移（向上为负），这里累计 scrollDelta（向上为正），两者互为相反数——所以
  /// 判断显隐时取负号方向：累计 < -18 才显示，> 18 则隐藏。每次手势开始与结束
  /// 清零，`abs() < 18` 不切换，避免轻微抖动让标题闪烁。
  double _chromeScrollDistance = 0;

  /// 底栏跟手是否已经开始（begin 之后、end 之前）。
  ///
  /// 用于「同一次手势只 end 一次」：ScrollEnd 通知与消息区 pointer-up 兜底都会
  /// 收尾，若没有这个标志，一次手势会向桥发两次 end（宿主因此多做一次吸附判定，
  /// 测试假桥也会记成两次）。它同时也是 pointer-up 兜底的触发条件——只有真的
  /// 在跟手时才需要收尾。
  bool _bottomBarDragActive = false;

  /// pending 滚动最多连续重试的帧数（约 8 帧 ≈ 130ms）。有界重试保证标志不会
  /// 无限存活——否则一旦目标 offset 永远追不上（如会话被清空），用户之后的每次
  /// 手动滚动都会被弹回。
  static const int _maxPendingScrollFrames = 8;

  /// Finding 1 修复：_scrollIndexByConversationId 里存此哨兵表示"离开时贴底"。
  /// 恢复时走 _scrollToBottomAfterFrame()，跟到最新底部，不受后台新消息影响。
  /// 15号计划：index 语义下 -1 天然不是合法 index，沿用同一个哨兵值。
  static const int _atBottomSentinel = -1;

  // 结构化选中态：面板 chip 点选后写入这些集合，不再写入 _inputController 文本。
  // 发送时与 _inputController 文本的正则识别结果合并，手动在输入框里打 #标签名 仍有效。
  final Set<String> _selectedTagChips = {}; // 普通标签名，不含 #
  final Set<String> _selectedSourceChips =
      {}; // source 值（picacg/jm/ehentai/nhentai）
  bool _selectedLocalOnly = false;

  /// 15轮05号计划：面板 `#搜图` chip 的选中态（对本次发送的图片执行以图搜源）。
  /// 只作用于当轮，不参与长期持久化（步骤 7-b），故无对应长期区 chip。
  bool _selectedSearchByImage = false;

  /// 15轮03号计划：待发送的图片附件（用户所选源文件的**绝对路径**，未压缩未落盘；
  /// 压缩落盘发生在 _send() 内）。附件草稿不跨会话、不跨重启（见计划「不执行的内容」）。
  final List<String> _pendingAttachments = [];

  /// 15轮03号计划：_send() 在 isLoading 置位前有一段 await 窗口（标签初始化、
  /// 压缩落盘），期间用户可能再点发送/回车造成重复发送；该标志只覆盖准备和
  /// 提交阶段，控制器接纳后即释放，不锁住后续模型生成。
  bool _sendInFlight = false;
  int _composerSubmissionSerial = 0;
  int _composerDraftRevision = 0;

  final AiPromptTagSettingsController _promptTagSettings =
      AiPromptTagSettingsController.instance;

  static const Map<String, String> _sourceByTagName = aiPromptSourceTagToSource;

  /// 40 号计划 §6.5.7：受「R18 内置源可见性」开关约束的固定来源标签名。
  ///
  /// 只影响 UI 展示；发送时的来源过滤与工具裁剪由 foundation 侧统一负责。
  /// 过滤遍历复用 `ai_prompt_tags.dart` 的 [visibleAiPromptSourceTagNames]，
  /// 唯一谓词是 [ComicSourceSettings.isSourceListed]（不复制内置源 key 集合）。
  Set<String> get _visibleSourceTagNames => visibleAiPromptSourceTagNames(
        ComicSourceSettings.fromSettings(appdata.settings).isSourceListed,
      ).toSet();

  /// 40 号计划 §6.5.7：R18 开关切换/导入后来源可见性变化，提示词面板 chips 与
  /// 下载清单 FAB 必须立即刷新——设置页是从侧栏推的非 opaque 路由，返回时下方
  /// 的 AI tab 不会自动重建，只能靠 [ComicSource.availabilityChanges] 通知。
  ///
  /// 同时清掉结构化选中态里刚被隐藏的来源：否则 chip 已不可见、`_selectedSourceChips`
  /// 仍带着它继续参与发送限制，UI 与真实生效范围会不一致（foundation 侧还会做
  /// 兜底过滤，但页面不该把「看不见的选中」留在状态里）。
  void _onSourceVisibilityChanged() {
    if (!mounted) return;
    final visible = _visibleSourceTagNames;
    final hiddenSelectedSources = _sourceByTagName.entries
        .where((entry) =>
            !visible.contains(entry.key) &&
            _selectedSourceChips.contains(entry.value))
        .map((entry) => entry.value)
        .toList();
    if (hiddenSelectedSources.isNotEmpty) {
      setState(() {
        _selectedSourceChips.removeAll(hiddenSelectedSources);
        _resetSourceRestriction = _selectedSourceChips.isEmpty;
      });
    } else {
      setState(() {});
    }
    _promptPanelEntry?.markNeedsBuild();
  }

  @override
  void initState() {
    super.initState();
    _inputController = TextEditingController();
    _scrollController = ScrollController();
    _queuedScrollController = ScrollController();
    _drawerController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    )..addStatusListener(_onDrawerStatusChanged);
    // 113 号计划 D7：展开面板的 800ms 过渡；状态监听只在「收起动画结束」时
    // 卸载面板层（见 _onComposerExpandStatusChanged）。
    _composerExpandController = AnimationController(
      vsync: this,
      duration: _kComposerExpandDuration,
    )..addStatusListener(_onComposerExpandStatusChanged);
    _composerExpandCurve = CurvedAnimation(
      parent: _composerExpandController,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeOutCubic,
    );
    _promptTagSettings.addListener(_onPromptTagSettingsUpdate);
    ComicSource.availabilityChanges.addListener(_onSourceVisibilityChanged);
    _promptTagSettings.initialize();
    _loadController();
  }

  // ---------------------------------------------------------------------------
  // 111 号计划 v8 会话侧栏：自绘抽屉 + 跟手开合（含系统返回/焦点语义）
  // ---------------------------------------------------------------------------

  /// 打开时向当前路由登记本地历史条目：系统返回 / Navigator.pop 会先移除
  /// 该条目（只关侧栏），而不是把整个 AI 页面 pop 掉。
  void _registerDrawerHistoryEntry() {
    if (_drawerHistoryEntry != null) return;
    final route = ModalRoute.of(context);
    if (route == null) return;
    late final LocalHistoryEntry entry;
    entry = LocalHistoryEntry(onRemove: () {
      // 程序化关闭会先把字段清空再移除条目，此时这里不再重复关栏。
      if (!identical(_drawerHistoryEntry, entry)) return;
      _drawerHistoryEntry = null;
      _restoreDrawerButtonFocus = true;
      if (mounted) _animateDrawerTo(0);
    });
    _drawerHistoryEntry = entry;
    _drawerHostRoute = route;
    route.addLocalHistoryEntry(entry);
  }

  /// 只摘除登记的历史条目、不驱动动画：手势取消时用。侧栏可能一分未开，
  /// 条目残留会吞掉用户下一次返回键。
  void _discardDrawerHistoryEntry() {
    final entry = _drawerHistoryEntry;
    if (entry == null) return;
    _drawerHistoryEntry = null;
    _drawerHostRoute?.removeLocalHistoryEntry(entry);
  }

  /// 程序化关闭：先清字段阻止 onRemove 重复关栏，再从路由移除条目。
  void _removeDrawerHistoryEntry() {
    if (_drawerHistoryEntry == null) return;
    _discardDrawerHistoryEntry();
    _animateDrawerTo(0);
  }

  void _animateDrawerTo(double target) {
    _drawerController.animateTo(
      target,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  void _openDrawer() {
    if (!mounted) return;
    FocusManager.instance.primaryFocus?.unfocus();
    _registerDrawerHistoryEntry();
    _animateDrawerTo(1);
  }

  void _closeDrawer() {
    _restoreDrawerButtonFocus = true;
    if (_drawerHistoryEntry != null) {
      _removeDrawerHistoryEntry();
    } else if (_drawerController.value > 0) {
      // 没有登记条目（例如测试直连）时也要真的收起来。
      _animateDrawerTo(0);
    }
  }

  /// v8 吸附阈值：开栏看 0.32、收栏看 0.76（按手势起始状态选，不要求先越过
  /// 另一侧分界线）；速度超过 ±420 px/s 时直接按方向吸附。
  void _settleDrawer({double velocity = 0, bool closing = false}) {
    final snapOpenAt = closing ? 0.76 : 0.32;
    if (velocity > 420 ||
        (velocity >= -420 && _drawerController.value >= snapOpenAt)) {
      _openDrawer();
    } else {
      _closeDrawer();
    }
  }

  void _updateDrawer(double width, DragUpdateDetails details) {
    if (width <= 0) return;
    _drawerController.value =
        (_drawerController.value + details.delta.dx / width).clamp(0.0, 1.0);
  }

  void _onDrawerStatusChanged(AnimationStatus status) {
    if (status != AnimationStatus.dismissed || !_restoreDrawerButtonFocus) return;
    _restoreDrawerButtonFocus = false;
    if (!mounted) return;
    _drawerButtonFocus.requestFocus();
  }

  void _beginDrawerDrag() {
    _drawerController.stop();
    _registerDrawerHistoryEntry();
  }

  /// 消息区（不含顶栏/输入区）右滑开栏的手势层。
  ///
  /// 同时挂两个识别器：
  /// * [_DrawerOpenDrag]：横滑开侧栏；
  /// * [_ChromeSwipeDrag]：短会话（列表完全不可滚动、Scrollable 自己没装上
  ///   竖向拖拽）时兜底驱动底栏跟手与浮动标题（M1）。可滚动时该识别器在
  ///   `isPointerAllowed` 就退出，不参与竞技，不会与列表抢事件。
  ///
  /// 最外层 Listener 做 pointer-up 兜底收尾：拖动被取消 / 列表重建导致
  /// ScrollEnd 缺失时，避免底栏卡在「跟手中」不吸附（v8 预览同样在
  /// `Listener.onPointerUp` 收尾，见 preview.dart:516）。
  Widget _swipeToOpen(double width, Widget child) => RawGestureDetector(
        behavior: HitTestBehavior.opaque,
        gestures: {
          _DrawerOpenDrag: GestureRecognizerFactoryWithHandlers<_DrawerOpenDrag>(
            _DrawerOpenDrag.new,
            (_DrawerOpenDrag gesture) {
              gesture.dragStartBehavior = DragStartBehavior.down;
              gesture.onStart = (_) => _beginDrawerDrag();
              gesture.onUpdate = (details) => _updateDrawer(width, details);
              gesture.onEnd = (details) =>
                  _settleDrawer(velocity: details.primaryVelocity ?? 0);
              gesture.onCancel = () {
                // 手势被取消（指针被系统取消 / 识别器被抢走）：无条件摘掉
                // onStart 时登记的历史条目——即使侧栏一分未开（value == 0），
                // 残留条目也会吞掉用户下一次返回键。
                _discardDrawerHistoryEntry();
                // 有位移时按当前进度回弹/补齐；value == 0 只清条目、不播动画。
                if (_drawerController.value > 0 &&
                    !_drawerController.isAnimating) {
                  _settleDrawer();
                }
              };
            },
          ),
          _ChromeSwipeDrag:
              GestureRecognizerFactoryWithHandlers<_ChromeSwipeDrag>(
            () => _ChromeSwipeDrag(isEnabled: () => _messageListCannotScroll),
            (_ChromeSwipeDrag gesture) {
              gesture.dragStartBehavior = DragStartBehavior.down;
              gesture.onStart = _onChromeSwipeStart;
              gesture.onUpdate = _onChromeSwipeUpdate;
              gesture.onEnd = (_) => _finishChromeGestureDrag();
              gesture.onCancel = _finishChromeGestureDrag;
            },
          ),
        },
        child: Listener(
          onPointerUp: (_) => _finishChromeGestureDrag(),
          onPointerCancel: (_) => _finishChromeGestureDrag(),
          child: child,
        ),
      );

  /// 遮罩与侧栏上的横滑 / 点击层（v8 的 `_dragArea`）。
  Widget _drawerDragArea(
    double width, {
    Widget? scrim,
    Widget? child,
  }) =>
      GestureDetector(
        behavior: HitTestBehavior.opaque,
        supportedDevices: const {
          PointerDeviceKind.mouse,
          PointerDeviceKind.touch,
          PointerDeviceKind.stylus,
          PointerDeviceKind.trackpad,
        },
        dragStartBehavior: DragStartBehavior.down,
        onHorizontalDragStart: (_) => _beginDrawerDrag(),
        onHorizontalDragUpdate: (details) => _updateDrawer(width, details),
        onHorizontalDragEnd: (details) => _settleDrawer(
          velocity: details.primaryVelocity ?? 0,
          closing: true,
        ),
        onHorizontalDragCancel: () => _settleDrawer(closing: true),
        onTap: scrim == null ? null : _closeDrawer,
        child: scrim ?? child,
      );

  int _beginConversationLoad(String? id) {
    _conversationLoadPending = true;
    _pendingConversationId = id;
    return ++_conversationLoadTicket;
  }

  int _invalidateConversationLoad() {
    _conversationLoadPending = false;
    _pendingConversationId = null;
    return ++_conversationLoadTicket;
  }

  bool _isCurrentConversationLoad(int ticket) =>
      mounted && ticket == _conversationLoadTicket;

  bool _acceptConversationLoad(int ticket, AiConversationController ctrl) {
    if (!_isCurrentConversationLoad(ticket)) return false;
    _conversationLoadPending = false;
    _pendingConversationId = null;
    return !ctrl.isDisposed;
  }

  Future<void> _loadController() async {
    final ticket = _beginConversationLoad(null);
    final lastId = await AiConversationStore.loadLastActiveId();
    if (!_isCurrentConversationLoad(ticket)) return;
    _pendingConversationId = lastId;
    final ctrl = await AiConversationRegistry.instance.getOrCreate(lastId);
    if (_acceptConversationLoad(ticket, ctrl)) {
      // Fix B（13号计划）：先置 pending（Opacity=0 遮住首帧），再 setState 触发渲染，
      // 防止列表在第一帧渲染出旧位置/顶部后才 jumpTo，产生可见跳帧。
      // Fix C（13号计划）：改为 _restoreScrollOffsetAfterFrame——有记忆位置就恢复，
      // 无记忆（新会话/首次）则到底部。切 tab 回来也走此路径（dispose() 已保存）。
      _restoreScrollOffsetAfterFrame(ctrl);
      setState(() {
        _controller = ctrl;
        // v8：进 AI 根页时浮动标题重置为可见。标题内容没有同步 API，先清空，
        // 有了 lastId 再异步从索引补（见 _loadConversationTitle）。
        _conversationTitle = null;
        _showConversationTitle = true;
        _chromeScrollDistance = 0;
      });
      _controller!.addListener(_onControllerUpdate);
      _restoreDraft(ctrl);
      if (lastId != null) unawaited(_loadConversationTitle(lastId));
    } else if (_isCurrentConversationLoad(ticket) && _controller == null) {
      await _newConversation();
    }
  }

  Future<void> _switchConversation(AiConversationMeta meta) async {
    final ticket = _beginConversationLoad(meta.id);
    // 113 号计划（D8）：展开态不跨会话，切会话先回普通输入区。
    _resetComposerExpansion(notify: true);
    _clearPromptPanelState();
    // 15轮03号计划：附件不跨会话带草稿（见计划「不执行的内容」）。
    _pendingAttachments.clear();
    // 15号计划：索引条目按当前会话的渲染项算，换会话后 index 全部失效，先关面板。
    _closeIndexPanel();
    // 12号计划：必须在 await 之前读位置——await 之后 setState 会把列表
    // 换成新会话的内容，此时可见 index / offset 已不属于旧会话。
    _saveScrollOffset();
    final newCtrl = await AiConversationRegistry.instance.getOrCreate(meta.id);
    if (_acceptConversationLoad(ticket, newCtrl)) {
      // controller 生命周期交给 AiConversationRegistry 管理，切换会话时只
      // 摘除本页面挂的监听，不再 dispose()——旧会话若仍在跑 _runLoop()，
      // dispose 会导致后续 notifyListeners 命中 ChangeNotifier 的 disposed-assert。
      _controller?.removeListener(_onControllerUpdate);
      // Fix B（13号计划）：先置 pending（Opacity=0 遮住首帧），再 setState 触发渲染，
      // 防止新会话内容在第一帧出现在顶部/旧位置后才 jumpTo，产生可见跳帧。
      _restoreScrollOffsetAfterFrame(newCtrl);
      setState(() {
        _controller = newCtrl;
        // v8：切会话时浮动标题重置为可见并换成新会话标题（meta 自带，无需查索引）。
        _conversationTitle = meta.title;
        _showConversationTitle = true;
        _chromeScrollDistance = 0;
      });
      _controller!.addListener(_onControllerUpdate);
      _restoreDraft(newCtrl);
      final id = newCtrl.conversationId;
      if (id != null &&
          _isCurrentConversationLoad(ticket) &&
          identical(_controller, newCtrl) &&
          !newCtrl.isDisposed) {
        await AiConversationStore.saveLastActiveId(id);
      }
    }
  }

  Future<void> _newConversation() async {
    final ticket = _beginConversationLoad(null);
    // 113 号计划（D8）：新建会话同样回普通输入区。
    _resetComposerExpansion(notify: true);
    _clearPromptPanelState();
    // 15轮03号计划：附件不跨会话带草稿（见计划「不执行的内容」）。
    _pendingAttachments.clear();
    _closeIndexPanel();
    // 12号计划：先记下旧会话的阅读位置，之后切回它才能恢复。
    _saveScrollOffset();
    final newCtrl = await AiConversationRegistry.instance.getOrCreate(null);
    if (_acceptConversationLoad(ticket, newCtrl)) {
      _controller?.removeListener(_onControllerUpdate);
      // Fix B（13号计划）：先置 pending（Opacity=0 遮住首帧），再 setState 触发渲染。
      _restoreScrollOffsetAfterFrame(newCtrl);
      setState(() {
        _controller = newCtrl;
        // v8：新建会话没有落盘标题（发送首条消息时才会生成），浮动标题先不渲染。
        _conversationTitle = null;
        _showConversationTitle = true;
        _chromeScrollDistance = 0;
      });
      _controller!.addListener(_onControllerUpdate);
      _restoreDraft(newCtrl);
      if (newCtrl.conversationId != null &&
          _isCurrentConversationLoad(ticket) &&
          identical(_controller, newCtrl) &&
          !newCtrl.isDisposed) {
        await AiConversationStore.saveLastActiveId(newCtrl.conversationId!);
      }
    }
  }

  Future<void> _beforeDeleteConversation(String id) async {
    final owner = _controller;
    final current = owner?.conversationId == id;
    final invalidatesLoad =
        current || (_conversationLoadPending && _pendingConversationId == id);
    final ticket = invalidatesLoad
        ? _invalidateConversationLoad()
        : _conversationLoadTicket;
    if (current) {
      _controller?.removeListener(_onControllerUpdate);
    }
    // Invalidate before any disk-delete await: a late tool cannot publish an
    // attachment or save the removed conversation again.
    await AiConversationRegistry.instance.removeAndSettle(id);
    if (current &&
        _isCurrentConversationLoad(ticket) &&
        identical(_controller, owner)) {
      await _newConversation();
    }
  }

  /// 侧栏重命名成功后的回调：若重命名的正好是当前活跃会话，同步 controller
  /// 内存里的标题/自定义标志，避免用户重命名后立刻发消息触发 `_save()`，
  /// 内存里的旧标题反而把刚落盘的新标题覆盖回去。
  void _onConversationRenamed(String id, String newTitle) {
    if (_controller?.conversationId == id) {
      _controller!.applyExternalRename(newTitle);
      // v8：浮动标题展示的就是会话标题，重命名后必须同步，否则胶囊会一直停在
      // 旧标题直到下次切会话。
      if (mounted) setState(() => _conversationTitle = newTitle);
    }
  }

  /// 切到底部一次（用于 controller 重建/切会话后定位到最新消息）。
  /// 12号计划：改为置 pending 标志 + 逐帧收敛，首帧列表未完成懒加载布局
  /// （maxScrollExtent 仍为 0 或仍是偏小的估算值）时不会静默跳过。
  /// 15号计划：贴底继续用像素目标（maxScrollExtent 才是真底部），
  /// 同时把首帧锚点重置为 0，避免 State 重建时从历史锚点起跳。
  void _scrollToBottomAfterFrame({int? initialIndex}) {
    _followLatest = true;
    _userScrollInProgress = false;
    _followTimer?.cancel();
    _pendingScrollToBottom = true;
    _pendingScrollIndex = null;
    _initialScrollIndex = initialIndex ??
        math.max(0, _controller == null ? 0 : _itemCountOf(_controller!) - 1);
    _pendingBottomReanchor = true;
    _resetPendingScrollCounters();
    _schedulePendingScroll();
  }

  /// 恢复到某个具体 item index（用于页内切回曾经翻过历史的会话）。
  /// 15号计划：index 语义——把该条消息顶到视口顶部，与像素 offset 不同，
  /// 消息高度重算（字体/宽度变化、markdown 重排）后仍指向同一条消息。
  void _scrollToIndexAfterFrame(int index) {
    _followLatest = false;
    _userScrollInProgress = false;
    _followTimer?.cancel();
    _pendingScrollToBottom = false;
    _pendingScrollIndex = index;
    _pendingBottomReanchor = false;
    // State 全新创建时 ScrollablePositionedList 会直接用它做首帧锚点，
    // 后续 pending 的 jumpTo 落在同一 index 上，用户看不到二次跳动。
    _initialScrollIndex = index;
    _resetPendingScrollCounters();
    _schedulePendingScroll();
  }

  /// 页内切会话时：有记忆位置就恢复，没有（新会话/首次访问）就到底部。
  ///
  /// Finding 1 修复：saved == _atBottomSentinel 表示离开时贴底，同样走
  /// _scrollToBottomAfterFrame()，让 pending 收敛追到"当前底部"（含后台新消息），
  /// 而不是恢复一个已过时的绝对像素、阻断后续贴底自动跟随。
  void _restoreScrollOffsetAfterFrame(AiConversationController ctrl) {
    final id = ctrl.conversationId;
    final saved = id == null ? null : _scrollIndexByConversationId[id];
    // 恢复目标属于"即将切进来"的会话，itemCount 不能读上一帧的 _listItemCount，
    // 必须按新 controller 的消息重算，否则 clamp 用的是旧会话的长度。
    final itemCount = _itemCountOf(ctrl);
    final target = _sanitizeSavedIndex(saved, itemCount);
    // Restoration belongs to this page, never a stale PageStorage offset.
    _messagePageStorage = PageStorageBucket();
    if (target == null) {
      _scrollToBottomAfterFrame(initialIndex: math.max(0, itemCount - 1));
    } else {
      _scrollToIndexAfterFrame(target);
    }
  }

  /// 把记忆表里的值归一成合法 index；返回 null 表示"该走贴底"。
  ///
  /// 容错三类脏值（均重置为 0 = 列表顶部，绝不抛异常）：
  /// - double（开发期热重载残留的旧像素 offset 语义）；
  /// - 负数（除哨兵外没有合法负 index）；
  /// - 超出当前 itemCount（会话被清空或消息变少）。
  static int? _sanitizeSavedIndex(Object? saved, int itemCount) {
    if (saved == null) return null;
    if (saved is! num) return null;
    final raw = saved;
    if (raw == _atBottomSentinel) return null;
    if (itemCount <= 0) return null;
    // 旧像素语义（double）无法映射成 index，按"重置到顶部"处理。
    final index = raw is int ? raw : 0;
    if (index < 0 || index > itemCount - 1) return 0;
    return index;
  }

  /// 112 号计划：折叠开关翻转后重排滚动锚点。
  ///
  /// 折叠会把 display item 合并 / 拆开，列表 index 语义整体改变：阅读位置记忆表
  /// （[_scrollIndexByConversationId]）里的旧 index 在新表里会静默指到别的消息，
  /// ScrollablePositionedList 的锚点甚至可能落到新 itemCount 之外。底部是唯一
  /// 与旧 index 无关的稳定锚点，因此统一回到底部（最新内容），也符合「刚改完
  /// 显示选项通常要看最新一轮」的预期。postFrame 等本帧按新 itemCount 完成
  /// 布局后再落位。
  void _handleFoldSettingChanged() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _controller == null) return;
      _scrollToBottomAfterFrame();
    });
  }

  /// 112 号计划：从设置页返回 AI 页时补一次重建。
  ///
  /// 折叠开关（设置 192）只在 build 时读；而 AI 页是保活的 tab 页，设置页是
  /// 根导航上的 push，返回时**不会**自动 rebuild（实测：push/pop 后折叠态不变）。
  /// 这里借主会话已经挂好的 `ExploreRouteScope` 路由恢复接缝，在重新成为当前
  /// 路由后对比开关值，变了才 setState —— build 里的 [_lastFoldEnabledInBuild]
  /// 检测随后负责按新 itemCount 重排滚动锚点（见 [_handleFoldSettingChanged]）。
  @override
  void onExploreRouteRestored() {
    if (!mounted) return;
    final enabled = isAiToolRunFoldEnabled;
    if (_lastFoldEnabledInBuild == null || _lastFoldEnabledInBuild == enabled) {
      return;
    }
    setState(() {});
  }

  int _itemCountOf(AiConversationController ctrl) =>
      _buildDisplayItems(
        ctrl.displayMessages,
        foldEnabled: isAiToolRunFoldEnabled,
        streamingMessage: ctrl.streamingMessage,
      ).length +
      (ctrl.pendingDownload != null ? 1 : 0);

  /// 保存当前会话的阅读位置。只在列表已 attach 时写入——未 attach 时读不到
  /// 位置，若兜底写 0 会把有效位置覆盖成"顶部"。
  ///
  /// Finding 1 修复：若离开时已贴底（距底 ≤ 200dp），存哨兵 _atBottomSentinel
  /// 而非具体位置。恢复时哨兵走 _scrollToBottomAfterFrame，保证后台继续产出的
  /// 新消息仍能被跟随（原来存绝对像素导致 nearBottom 判定永远为假）。
  ///
  /// 15号计划两点变化：
  /// 1. 非贴底时存"当前最小可见 index"（视口顶部那条）。itemPositions 底层是
  ///    Set<Element> 的挂载顺序、不按 index 排序，必须自己取 min，不能用 first。
  /// 2. 流式输出进行中不写具体 index（消息还在增长，index 会偏移）；但贴底哨兵
  ///    与 index 无关，仍然照写，否则流式期间切 tab 回来会丢掉贴底跟随。
  ///
  /// "距底 ≤ 200dp 存哨兵"的判据保持像素语义不变：UnboundedCustomScrollView 的
  /// maxScrollExtent 始终是当前锚点坐标系下的真实底部，maxScrollExtent - pixels
  /// 仍然等于"到内容底部还剩多少"，与换组件前完全同义。
  void _saveScrollOffset() {
    final id = _controller?.conversationId;
    if (id == null) return;
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    final nearBottom = pos.maxScrollExtent - pos.pixels <= 200;
    if (nearBottom) {
      _scrollIndexByConversationId[id] = _atBottomSentinel;
      return;
    }
    if (_controller!.isLoading) return;
    final positions = _itemPositionsListener.itemPositions.value;
    if (positions.isEmpty) return;
    _scrollIndexByConversationId[id] =
        positions.map((p) => p.index).reduce(math.min);
  }

  bool get _hasPendingScroll =>
      _pendingScrollToBottom || _pendingScrollIndex != null;

  /// Finding 2 修复：用 _pendingScrollScheduled 去重，避免同一帧内
  /// _onControllerUpdate 和已在途的 postFrame 链都调用 _applyPendingScroll，
  /// 导致 _pendingScrollFrames / _lastPendingScrollExtent 在同一布局帧被
  /// 累计两次、extentSettled 提前误判为 true 而清标志。
  void _schedulePendingScroll() {
    if (_pendingScrollScheduled) return;
    _pendingScrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pendingScrollScheduled = false;
      if (!mounted) return;
      _applyPendingScroll();
    });
  }

  /// 目标还不存在（列表未 attach 或还没内容）时的等待：自排帧有上限，超限后
  /// 标志继续保留，交给 _onControllerUpdate 在消息真正渲染进列表时补一次。
  void _waitForPendingScrollTarget() {
    _pendingScrollWaitFrames++;
    if (_pendingScrollWaitFrames < _maxPendingScrollFrames) {
      _schedulePendingScroll();
    }
  }

  /// 执行一次 pending 滚动（仅由 postFrame 链调用）。落位成功（或重试预算耗尽）
  /// 立即清标志，避免与 _onControllerUpdate 里"贴底自动跟随"两条路径互相干扰。
  ///
  /// Finding 2 修复要点：
  /// 1. 此方法只由 _schedulePendingScroll 的 postFrame 回调调用，预算只在真实帧
  ///    边界推进，不再被 _onControllerUpdate 直接消耗（那边改为调
  ///    _schedulePendingScroll，已去重）。
  /// 2. "到底部"语义要求清标志时 offset 真的贴底：仅 extentSettled 不够，因为
  ///    content 仍在增长时 extentSettled 可能偶发为 true（两帧之间 maxExtent
  ///    恰好相等）。加 effectivelyAtTarget 守卫（距底 ≤ 200dp）。
  /// 3. 预算耗尽时对"到底部"做一次最终 jumpTo，确保 offset 贴底后再清标志，
  ///    否则 offset 停在旧像素、nearBottom 判定为假、后续跟随永久失效。
  void _applyPendingScroll() {
    if (!_hasPendingScroll) return;
    // 15号计划：index 目标走独立分支——jumpTo(index:) 是精确重排锚点，
    // 不存在"maxScrollExtent 估算偏小"问题，落位一次即可，不需要逐帧收敛。
    if (_pendingScrollIndex != null) {
      _applyPendingIndexScroll();
      return;
    }
    // 列表还没 attach（controller 刚 setState / 空会话只显示引导页）：
    // 标志保留，等下一帧或下一次 _onControllerUpdate 触发的 _schedulePendingScroll。
    if (!_scrollController.hasClients) {
      _waitForPendingScrollTarget();
      return;
    }
    // 15号计划实测结论：ScrollablePositionedList 用的是 UnboundedCustomScrollView，
    // maxScrollExtent 允许为负（不像普通 Viewport 会 max(0, ...) 截断），
    // 因此无论锚点 positionedIndex 停在哪一条，maxScrollExtent 始终等于
    // "当前锚点坐标系下的真实内容底部"，pixels 收敛逻辑无需先把锚点归零。
    // 内容不足一屏时 min == max，视口自动钉死在唯一合法位置（全部内容可见）。
    final pos = _scrollController.position;
    final maxExtent = pos.maxScrollExtent;
    final target = maxExtent;
    // 列表尚未完成首次布局：等下一帧或下一次 _onControllerUpdate，
    // 不消耗收敛预算、不判定失败。
    //
    // 15号计划：这里原来的判据是 maxExtent <= 0。换成 UnboundedCustomScrollView
    // 之后 maxScrollExtent 允许为负（内容不足一屏时 min == max < 0），旧判据会把
    // "已经布局好的短会话"误判成"还没渲染"，把 8 帧等待预算耗尽后 pending 标志
    // 永远留着，Opacity 卡在 0 → 短会话整页不可见。改用 ScrollPosition 自己的
    // 布局完成标志，长会话（maxExtent > 0）行为与 12/13号计划完全一致。
    if (!pos.hasContentDimensions ||
        !pos.hasViewportDimension ||
        _listItemCount <= 0) {
      _waitForPendingScrollTarget();
      return;
    }
    if (_pendingBottomReanchor && _itemScrollController.isAttached) {
      _pendingBottomReanchor = false;
      _itemScrollController.jumpTo(index: _listItemCount - 1);
      _schedulePendingScroll();
      return;
    }
    if (_scrollController.offset != target) {
      _scrollController.jumpTo(target);
    }
    _pendingScrollFrames++;
    final extentSettled = _lastPendingScrollExtent == maxExtent;
    // Finding 2 修复：到底部时还需确认 offset 真正贴底（防止 extentSettled 在
    // content 仍增长时偶发为 true 而提前清标志）。
    final effectivelyAtTarget = maxExtent - _scrollController.offset <= 200;
    final reachedTarget = extentSettled && effectivelyAtTarget;
    _lastPendingScrollExtent = maxExtent;
    if (reachedTarget || _pendingScrollFrames >= _maxPendingScrollFrames) {
      // Finding 2 修复：预算耗尽时若仍未贴底（content 持续增长导致收敛追不上），
      // 做最后一次 jumpTo 确保 offset == 当前 maxExtent，使 nearBottom=true，
      // 让 _onControllerUpdate 的自动跟随能立即接管后续新消息。
      if (_pendingScrollToBottom && _scrollController.hasClients) {
        final finalMax = _scrollController.position.maxScrollExtent;
        if (_scrollController.position.maxScrollExtent -
                _scrollController.offset >
            200) {
          _scrollController.jumpTo(finalMax);
        }
      }
      _clearPendingScroll();
      return;
    }
    // maxExtent 可能随后续 item 构建继续增长，下一帧再追一次。
    _schedulePendingScroll();
  }

  /// 15号计划：index 目标的落位。等三件事就绪即可一次跳到位：
  /// ItemScrollController 已 attach（列表已建）、itemCount > 0、
  /// ScrollController 已有 position（fork 的 _jumpTo 内部会调 jumpTo(0)）。
  void _applyPendingIndexScroll() {
    final target = _pendingScrollIndex!;
    if (!_itemScrollController.isAttached ||
        _listItemCount <= 0 ||
        !_scrollController.hasClients) {
      _waitForPendingScrollTarget();
      return;
    }
    // 只用 jumpTo，不用 scrollTo——fork 把 primary/secondary 两个内部列表塞进
    // 同一个 ScrollController，scrollTo 的"远距离过渡"分支会让一个
    // ScrollController 绑出两个 ScrollPosition，命中 Flutter 的单 position 断言。
    _itemScrollController.jumpTo(index: target.clamp(0, _listItemCount - 1));
    _clearPendingScroll();
  }

  void _clearPendingScroll() {
    _pendingBottomReanchor = false;
    _pendingScrollToBottom = false;
    _pendingScrollIndex = null;
    _resetPendingScrollCounters();
    // Fix B（13号计划）：pending 清除后触发重建，使 Opacity 从 0 恢复到 1.0，
    // 列表直接呈现在正确位置，用户不会看到任何跳帧。
    if (mounted) setState(() {});
  }

  void _resetPendingScrollCounters() {
    _pendingScrollFrames = 0;
    _pendingScrollWaitFrames = 0;
    _lastPendingScrollExtent = null;
  }

  /// 按会话 id 恢复输入框草稿；没有草稿则清空，避免残留上一个会话的文字。
  void _restoreDraft(AiConversationController ctrl) {
    final draft = _draftsByConversationId[ctrl.conversationId ?? ''] ?? '';
    _inputController.text = draft;
    _inputController.selection = TextSelection.collapsed(
      offset: _inputController.text.length,
    );
  }

  void _saveDraft() {
    _draftsByConversationId[_controller?.conversationId ?? ''] =
        _inputController.text;
  }

  bool get _isPromptTagsLongTermEnabled => _promptTagSettings.longTermEnabled;

  Future<void> _setPromptTagsLongTermEnabled(bool value) =>
      _promptTagSettings.setLongTermEnabled(value);

  List<AiPromptTag> _loadPromptTagOptions() => _promptTagSettings.promptTags;

  void _onPromptTagSettingsUpdate() {
    if (!mounted) return;
    setState(() {});
    _promptPanelEntry?.markNeedsBuild();
  }

  List<String> _persistentPromptTagNames() =>
      _controller?.persistentPromptTags.map((tag) => tag.name).toList() ??
      const [];

  Set<String> _persistentAllowedSources() =>
      _controller?.persistentAllowedSearchSources ?? const {};

  Set<String> _sourceTagsInInput() {
    return _visibleSourceTagNames
        .where((name) => _containsPromptToken(name))
        .toSet();
  }

  Set<String> _selectedSourceTagNames() {
    if (_resetSourceRestriction || _containsPromptToken('不限来源')) {
      return const {};
    }
    final visible = _visibleSourceTagNames;
    // 面板 chip 选中态优先；若有结构化选中来源，直接返回对应 tag 名
    if (_selectedSourceChips.isNotEmpty) {
      return _sourceByTagName.entries
          .where((entry) =>
              visible.contains(entry.key) &&
              _selectedSourceChips.contains(entry.value))
          .map((entry) => entry.key)
          .toSet();
    }
    // fallback：手输文本里识别的来源标签
    final inputSources = _sourceTagsInInput();
    if (inputSources.isNotEmpty) return inputSources;
    // fallback：会话长期来源限制（只用于 chip 的 selected 展示，不是"真实选中"）
    final persistentSources = _persistentAllowedSources();
    return _sourceByTagName.entries
        .where((entry) =>
            visible.contains(entry.key) &&
            persistentSources.contains(entry.value))
        .map((entry) => entry.key)
        .toSet();
  }

  bool _containsPromptToken(String name) {
    final token = '#${name.replaceFirst(RegExp(r'^#'), '')}';
    return RegExp(
      '(^|$_promptTagBoundaryPattern)${RegExp.escape(token)}'
      '(?=$_promptTagBoundaryPattern|\$)',
      multiLine: true,
    ).hasMatch(_inputController.text);
  }

  // 注：不再提供程序化插入/删除输入框 token 的方法（_insertPromptToken/
  // _removePromptTokens 随本次结构化选中改造被移除）。面板 chip 点选只操作
  // _selectedTagChips/_selectedSourceChips/_selectedLocalOnly 结构化集合；
  // 手动在输入框正文里打出 #标签名 的旧路径仍受 _containsPromptToken 识别、
  // 由 parseAiPromptTags 在发送时解析，两条路径互不干扰。

  void _togglePromptTag(String name) {
    final normalized = name.replaceFirst(RegExp(r'^#'), '');
    if (_selectedTagChips.contains(normalized)) {
      _selectedTagChips.remove(normalized);
    } else {
      _selectedTagChips.add(normalized);
    }
    if (mounted) setState(() {});
    _promptPanelEntry?.markNeedsBuild();
  }

  /// 面板"#搜本地" chip 的选中/取消。与来源标签互斥范围而非并集来源，
  /// 不强制清空 `_selectedSourceChips`，选中时来源选择仅在取消本地限定后生效。
  void _toggleLocalOnlyTag() {
    _selectedLocalOnly = !_selectedLocalOnly;
    if (mounted) setState(() {});
    _promptPanelEntry?.markNeedsBuild();
  }

  /// 15轮05号计划：面板"#搜图" chip 的选中/取消（面板挂在 OverlayEntry 上，
  /// 与 [_toggleLocalOnlyTag] 同款：State setState + markNeedsBuild 双通知）。
  void _toggleSearchByImageTag() {
    _selectedSearchByImage = !_selectedSearchByImage;
    if (mounted) setState(() {});
    _promptPanelEntry?.markNeedsBuild();
  }

  void _toggleSourceTag(String name) {
    final source = _sourceByTagName[name];
    if (source == null) return;
    if (_selectedSourceChips.contains(source)) {
      _selectedSourceChips.remove(source);
    } else {
      _selectedSourceChips.add(source);
    }
    _resetSourceRestriction = _selectedSourceChips.isEmpty;
    if (mounted) setState(() {});
    _promptPanelEntry?.markNeedsBuild();
  }

  void _selectAllSources() {
    _selectedSourceChips.clear();
    _resetSourceRestriction = true;
    if (mounted) setState(() {});
    _promptPanelEntry?.markNeedsBuild();
  }

  Future<void> _clearPersistentPromptTags() async {
    await _controller?.clearPersistentPromptTags();
    _promptPanelEntry?.markNeedsBuild();
  }

  Future<void> _clearPersistentSources() async {
    await _controller?.clearPersistentSourceRestriction();
    _resetSourceRestriction = false;
    _promptPanelEntry?.markNeedsBuild();
    if (mounted) setState(() {});
  }

  Future<void> _clearPersistentLocalOnly() async {
    await _controller?.clearPersistentLocalOnly();
    _promptPanelEntry?.markNeedsBuild();
    if (mounted) setState(() {});
  }

  /// 15轮09号计划：「已了解」——永久隐藏「当前会话长期状态」说明卡片。
  ///
  /// 只写 settings[148]，不触碰长期状态本身；面板挂在 OverlayEntry 上，
  /// 单靠 setState 不会重建它，必须同 _clearPersistentLocalOnly 一样先
  /// markNeedsBuild 再 setState。
  void _dismissPersistentStateCard() {
    appdata.settings[aiPersistentCardDismissedSettingIndex] = '1';
    appdata.updateSettings();
    _promptPanelEntry?.markNeedsBuild();
    if (!mounted) return;
    setState(() {});
    // ⚠️ 严禁 showToast（本项目是 no-op 空实现），提示一律走 SnackBar。
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('后续有问题请到设置里查看'.tl),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  void _togglePromptPanel() {
    if (_promptPanelEntry != null) {
      _closePromptPanel();
    } else {
      _showPromptPanel();
    }
  }

  void _showPromptPanel() {
    if (_promptPanelEntry != null || !mounted) return;
    final buttonContext = _promptTagButtonKey.currentContext;
    final buttonBox = buttonContext?.findRenderObject() as RenderBox?;
    if (buttonBox == null || !buttonBox.hasSize) return;
    final media = MediaQuery.of(context);
    final buttonTop = buttonBox.localToGlobal(Offset.zero).dy;
    final maxHeight = (buttonTop - media.padding.top - 16).clamp(96.0, 480.0);
    final panelWidth = (media.size.width - 16).clamp(240.0, 380.0);
    final tagRowBox =
        _pendingTagRowKey.currentContext?.findRenderObject() as RenderBox?;
    final tagRowHeight =
        (tagRowBox?.hasSize ?? false) ? tagRowBox!.size.height : 0.0;

    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (overlayContext) => Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _closePromptPanel,
              child: const ColoredBox(color: Colors.transparent),
            ),
          ),
          CompositedTransformFollower(
            link: _promptPanelLink,
            showWhenUnlinked: false,
            targetAnchor: Alignment.topLeft,
            followerAnchor: Alignment.bottomLeft,
            offset: Offset(0, -8 - tagRowHeight),
            child: Material(
              elevation: 10,
              borderRadius: BorderRadius.circular(16),
              clipBehavior: Clip.antiAlias,
              color: Theme.of(overlayContext).colorScheme.surfaceContainer,
              child: SizedBox(
                width: panelWidth,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: maxHeight),
                  child: _buildPromptPanel(overlayContext),
                ),
              ),
            ),
          ),
        ],
      ),
    );
    _promptPanelEntry = entry;
    Overlay.of(context).insert(entry);
    if (mounted) setState(() {});
  }

  void _closePromptPanel() {
    final entry = _promptPanelEntry;
    _promptPanelEntry = null;
    entry?.remove();
    if (mounted) setState(() {});
  }

  void _clearPromptPanelState() {
    final entry = _promptPanelEntry;
    _promptPanelEntry = null;
    entry?.remove();
    _resetSourceRestriction = false;
    _selectedTagChips.clear();
    _selectedSourceChips.clear();
    _selectedLocalOnly = false;
    _selectedSearchByImage = false;
  }

  // ---------------------------------------------------------------------------
  // 15号计划 Feature 2：消息索引面板
  // ---------------------------------------------------------------------------

  /// 打开索引面板，并挂上"可见 index → 高亮"的监听。
  ///
  /// 监听只在面板可见期间存在：itemPositions 在每次滚动的 postFrame 都会更新，
  /// 常驻监听会把整页 setState 频率抬到与滚动同频。
  void _openIndexPanel() {
    if (_indexPanelVisible) return;
    _itemPositionsListener.itemPositions.addListener(_onVisibleItemsChanged);
    setState(() {
      _indexPanelVisible = true;
      _visibleIndices = _currentVisibleIndices();
    });
  }

  void _closeIndexPanel() {
    // 17号计划步骤 7：停止逻辑放在 early-return **之前**。
    // 面板还会因点遮罩、切会话、返回键等路径关闭，把停止收在这个唯一出口里
    // 比散在各手势回调里更难漏；放在 return 之前是为了即使状态已是"不可见"
    // （重复调用、或其它路径先改了标志）也一定能把 Ticker 停掉。
    _stopEdgeAutoScroll();
    if (!_indexPanelVisible) return;
    _itemPositionsListener.itemPositions.removeListener(_onVisibleItemsChanged);
    setState(() {
      _indexPanelVisible = false;
      _visibleIndices = const {};
    });
  }

  /// itemPositions 变化回调。该 notifier 由 PositionedList 在 postFrame 里更新，
  /// 不在 build/layout 阶段，因此这里 setState 是安全的。
  /// 只有集合真的变了才 setState，避免滚动中每帧无谓重建。
  void _onVisibleItemsChanged() {
    if (!mounted || !_indexPanelVisible) return;
    final next = _currentVisibleIndices();
    if (_sameIndexSet(next, _visibleIndices)) return;
    setState(() => _visibleIndices = next);
  }

  Set<int> _currentVisibleIndices() =>
      _itemPositionsListener.itemPositions.value.map((p) => p.index).toSet();

  static bool _sameIndexSet(Set<int> a, Set<int> b) =>
      a.length == b.length && a.containsAll(b);

  /// 面板条目缓存的版本键：会话 id + 渲染项数 + 最后一条消息的文本长度。
  /// 流式输出时最后一条 assistant 消息在增长，长度变化会让预览文本跟着刷新；
  /// 其余 setState（输入框、标签面板）不改这三项，直接命中缓存。
  /// 17号计划步骤 11：过滤条件也必须进版本键。「仅显示用户对话」改了但会话内容
  /// 没变时，上面三项全都一样，不并进来就会命中旧缓存——表现为"开关拨了没反应"，
  /// 且不报错、不变红。
  String _indexEntriesVersionKey() {
    final messages = _controller?.displayMessages ?? const <AiChatMessage>[];
    final lastLength = messages.isEmpty ? 0 : messages.last.text.length;
    return '${_controller?.conversationId ?? ''}'
        '|${_displayItems.length}|${messages.length}|$lastLength'
        '|${_indexUserOnly ? 1 : 0}';
  }

  /// 索引面板是否只列用户消息（设置 141，默认开启）。
  bool get _indexUserOnly =>
      appdata.settings[aiIndexUserOnlySettingIndex] == '1';

  /// 迷你索引条横线数上限（设置 142）。0 或非法值中的 0 表示不限制；
  /// 解析失败时退回默认 6，避免脏值把索引条画空。
  int get _indexBarMaxTicks {
    final raw = appdata.settings[aiIndexBarMaxTicksSettingIndex];
    final parsed = int.tryParse(raw);
    if (parsed == null || parsed < 0) return 6;
    return parsed;
  }

  /// 从当前渲染快照提取索引条目：默认只取 user 单条消息，
  /// 关闭「仅显示用户对话」（设置 141）后同时取 assistant。
  /// 工具调用分组（_ToolGroup）与工具类消息不进索引——它们不是用户会去回看的内容。
  ///
  /// index 口径与列表 itemCount 完全一致（即 _displayItems 下标），
  /// 跳转时可直接交给 ItemScrollController。
  List<_IndexEntry> _buildIndexEntries() {
    final key = _indexEntriesVersionKey();
    if (_cachedIndexEntriesKey == key) return _cachedIndexEntries;
    final userOnly = _indexUserOnly;
    final entries = <_IndexEntry>[];
    for (var i = 0; i < _displayItems.length; i++) {
      final item = _displayItems[i];
      if (item is! _SingleItem) continue;
      final type = item.message.type;
      // 17号计划步骤 11：默认只收 user；关闭设置后沿用 15 号计划的 user+assistant。
      if (userOnly) {
        if (type != AiChatMessageType.user) continue;
      } else if (type != AiChatMessageType.user &&
          type != AiChatMessageType.assistant) {
        continue;
      }
      // 15轮03号计划：带图消息在面板条目前缀显示 [图×N]。
      // （空文本+图片经桥接语后 text 非空，「（空消息）」分支实际不会出现在
      // 图片消息上；保留兜底不改 _indexPreviewText 本体。消息一经入列不可变，
      // 附件数不会事后变化，无需并入 _indexEntriesVersionKey。）
      final attachmentCount = item.message.attachmentPaths.length;
      final base = _indexPreviewText(item.message.text);
      entries.add(_IndexEntry(
        index: i,
        preview: attachmentCount == 0 ? base : '[图×$attachmentCount] $base',
        type: type,
      ));
    }
    _cachedIndexEntries = List.unmodifiable(entries);
    _cachedIndexEntriesKey = key;
    return _cachedIndexEntries;
  }

  /// 17号计划步骤 12：迷你索引条的数据源——全部用户消息在 _displayItems 里的下标。
  ///
  /// 与面板条目分开算：迷你索引条**始终只取 user**，不受「仅显示用户对话」开关
  /// 影响（该开关只管面板内容）。缓存键不含该设置值，正是因为它与设置无关。
  ///
  /// 迷你索引条常驻显示，每次滚动都会重建（ValueListenableBuilder），
  /// 因此这份列表必须缓存，不能每帧遍历 _displayItems。
  List<int> _userMessageIndices() {
    final messages = _controller?.displayMessages ?? const <AiChatMessage>[];
    final key = '${_controller?.conversationId ?? ''}'
        '|${_displayItems.length}|${messages.length}';
    if (_cachedUserIndicesKey == key) return _cachedUserIndices;
    final result = <int>[];
    for (var i = 0; i < _displayItems.length; i++) {
      final item = _displayItems[i];
      if (item is _SingleItem && item.message.type == AiChatMessageType.user) {
        result.add(i);
      }
    }
    _cachedUserIndices = List.unmodifiable(result);
    _cachedUserIndicesKey = key;
    return _cachedUserIndices;
  }

  /// 预览文本：折叠所有空白（含换行）后取前 30 个字符。
  /// 用 runes 截断而不是 substring，避免把 emoji 的代理对切成半个字符。
  static String _indexPreviewText(String text) {
    final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (flat.isEmpty) return '（空消息）';
    final runes = flat.runes.toList();
    if (runes.length <= 30) return flat;
    return '${String.fromCharCodes(runes.take(30))}…';
  }

  /// 把全局 Y 坐标换算成对应的消息 index 值。
  ///
  /// 拖选高亮（onLongPressMoveUpdate）与松手跳转（onLongPressEnd）共用此方法，
  /// 保证两者始终基于同一换算结果，不会出现高亮到 A 却跳到 B 的情形。
  ///
  /// 换算步骤：
  ///   1. 通过 _panelContentKey 取面板内容区的 RenderBox；
  ///   2. 把全局 Y 转成 box 局部 Y；
  ///   3. 加上面板列表当前滚动偏移，得到"从列表顶部算起的 Y"；
  ///   4. 除以行高取整，clamp 到合法区间，映射到 entries[rowIdx].index。
  int? _indexFromGlobalY(double globalY, List<_IndexEntry> entries) {
    if (entries.isEmpty) return null;
    final context = _panelContentKey.currentContext;
    if (context == null) {
      // 面板刚打开、内容区还没完成首帧 layout：直接返回第一条，不崩溃。
      return entries.first.index;
    }
    final box = context.findRenderObject() as RenderBox?;
    if (box == null) return entries.first.index;
    final local = box.globalToLocal(Offset(0, globalY));
    final scrollOffset =
        _panelScrollController.hasClients ? _panelScrollController.offset : 0.0;
    final scrolledY = local.dy + scrollOffset;
    final rowIdx = (scrolledY / _ConversationIndexPanelState.rowExtent)
        .floor()
        .clamp(0, entries.length - 1);
    return entries[rowIdx].index;
  }

  // ---------------------------------------------------------------------------
  // 17号计划步骤 4~7：拖选时的边缘自动滚动
  // ---------------------------------------------------------------------------

  /// 边缘区高度上限。基准是"内容区高度的 1/3"（用户描述的"上下 1/3 处"），
  /// 但面板最矮只有一行（rowExtent=52），无条件按 1/3 划分会让上下两区紧邻，
  /// 所以再压一道固定上限。1/3 划分本身已保证两区之和 ≤ 2/3 高度、永不重叠。
  static const double _edgeZoneMaxHeight = 96;

  /// 边缘区最大滚动速度（px/s）。rowExtent=52，1040 ≈ 每秒 20 行：
  /// 30 条消息的面板（内容 1560、可滚动余量约 1313）约 1.3 秒滚到头，
  /// 既能快速跨越一屏之外的中间段，又不至于一闪而过看不清落点。
  static const double _edgeScrollMaxSpeed = 1040;

  /// 起手抑制距离：手指离长按起点不足一行高度时不自动滚。
  ///
  /// 面板是"顶端对齐到长按起点"浮动出来的，手指天然就落在第一行附近，也就是
  /// **天然落在上缘区里**；长按点靠屏幕下方时面板还会被 clamp 上移，手指反而落到
  /// 面板下边缘之外（下缘区最深处）。若不加这道闸，任何一次长按只要有几像素抖动
  /// 就会立刻满速滚走，面板刚出现就跑到头。用一行高度作阈值：手指抖动是几像素级，
  /// 真要去边缘区必然移动远超一行。这是计划外补充的一条约束，理由见回写区。
  static const double _edgeScrollArmDistance =
      _ConversationIndexPanelState.rowExtent;

  /// 取手指在面板内容区里的局部 Y 与内容区高度。
  ///
  /// 与 _indexFromGlobalY **共用同一个 _panelContentKey 的 RenderBox**，因此两者
  /// 坐标系严格一致：这里判定"在上缘/下缘/中间"，那边换算 index，不会打架。
  ///
  /// 与 _indexFromGlobalY 的关键区别：**不做任何 clamp**。那边末步 clamp 到
  /// [0, len-1]，手指"刚好贴着面板底边"与"已经跑到面板下方 300px"返回值完全相同，
  /// 没法用来判定边缘、更算不出深入程度。
  ///
  /// 内容区未挂载（面板刚打开还没 layout、或空态没有 ListView）时返回 null。
  ({double localY, double height})? _panelLocalGeometry(double globalY) {
    final context = _panelContentKey.currentContext;
    if (context == null) return null;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.attached || !box.hasSize) return null;
    return (
      localY: box.globalToLocal(Offset(0, globalY)).dy,
      height: box.size.height,
    );
  }

  /// 按手指位置算出自动滚动速度（px/s，正=向下滚，0=不滚）。
  ///
  /// 速度随深入程度**递进**而不是进区即定速：
  ///   - 刚踩到区边界 → 深入度 0 → 速度 0
  ///   - 越靠面板边缘 → 深入度越大 → 越快
  ///   - 抵达边缘或越界之外 → 深入度封顶 1 → 满速保持，不因越得更远而无限加速
  ///
  /// 曲线取**平方**（depth²）而不是线性：区边界附近速度极小（深入 10% 只有 1%
  /// 速度），手指在中间区与边缘区之间徘徊时不会一跨过界就明显窜动；真要快滚
  /// 只需再往边缘挪一点。线性在边界处的斜率是常数，边界两侧手感会有台阶。
  double _edgeScrollSpeedFor(double localY, double height) {
    if (height <= 0) return 0;
    final zone = math.min(height / 3, _edgeZoneMaxHeight);
    if (zone <= 0) return 0;
    if (localY < zone) {
      // 上缘区：localY 越小（越靠顶）越深；越过顶端（负值）封顶。
      final depth = ((zone - localY) / zone).clamp(0.0, 1.0);
      return -_edgeScrollMaxSpeed * depth * depth;
    }
    final bottomZoneStart = height - zone;
    if (localY > bottomZoneStart) {
      final depth = ((localY - bottomZoneStart) / zone).clamp(0.0, 1.0);
      return _edgeScrollMaxSpeed * depth * depth;
    }
    return 0;
  }

  /// 按当前手指位置更新自动滚动状态（步骤 7 的启动/更新入口）。
  ///
  /// 只在 onLongPressMoveUpdate 里调：手指停着不动时不会再有回调，靠 Ticker 自持续。
  /// 已在运行时只改速度、不重启 Ticker（重启会把 elapsed 基准清零，白丢一帧）。
  void _updateEdgeAutoScroll() {
    final finger = _dragCurrentGlobal;
    final start = _longPressStartGlobal;
    if (finger == null || !_indexPanelVisible) {
      _stopEdgeAutoScroll();
      return;
    }
    // 起手抑制：手指还没离开长按起点一行以上，视为抖动，不滚。
    if (start != null && (finger - start).distance < _edgeScrollArmDistance) {
      _stopEdgeAutoScroll();
      return;
    }
    final geom = _panelLocalGeometry(finger.dy);
    if (geom == null) {
      _stopEdgeAutoScroll();
      return;
    }
    // 内容不足一屏（maxScrollExtent==0）时不启动，避免空转。
    if (!_panelScrollController.hasClients ||
        _panelScrollController.position.maxScrollExtent <= 0) {
      _stopEdgeAutoScroll();
      return;
    }
    final speed = _edgeScrollSpeedFor(geom.localY, geom.height);
    if (speed == 0) {
      _stopEdgeAutoScroll();
      return;
    }
    _edgeScrollSpeed = speed;
    final ticker = _edgeScrollTicker ??= createTicker(_onEdgeScrollTick);
    if (!ticker.isActive) {
      _lastEdgeTickElapsed = null;
      ticker.start();
    }
  }

  /// 停止自动滚动。幂等，可从任意出口重复调用。
  void _stopEdgeAutoScroll() {
    _edgeScrollSpeed = 0;
    _lastEdgeTickElapsed = null;
    final ticker = _edgeScrollTicker;
    if (ticker != null && ticker.isActive) {
      // canceled:true —— start() 返回的 TickerFuture 没人 await，
      // 用 stop() 正常完成会留下一个无人接的 future，cancel 语义才对。
      ticker.stop(canceled: true);
    }
  }

  /// 每帧推进：算位移 → jumpTo → 用当前手指坐标重算高亮。
  void _onEdgeScrollTick(Duration elapsed) {
    final last = _lastEdgeTickElapsed;
    _lastEdgeTickElapsed = elapsed;
    // 首帧只立基准（Ticker 第一次回调 elapsed 恒为 0），下一帧才有真实 dt。
    if (last == null) return;
    if (!mounted || _edgeScrollSpeed == 0) return;
    final dt = (elapsed - last).inMicroseconds / Duration.microsecondsPerSecond;
    if (dt <= 0) return;
    // 面板淡出后 _rendered=false，内容子树被移除、controller 无 client。
    // 沿用 _revealActiveEntry 的 hasClients + clamp 范式，越界 jumpTo 会抛断言。
    if (!_panelScrollController.hasClients) return;
    final position = _panelScrollController.position;
    final target = (position.pixels + _edgeScrollSpeed * dt)
        .clamp(position.minScrollExtent, position.maxScrollExtent);
    // 到头就停止推进，但**不停 Ticker**：手指还在边缘区，一旦方向反转或内容
    // 变长应当立即恢复滚动（用户已拍板"到头即停、不回弹"）。
    if (target != position.pixels) position.jumpTo(target);
    // 关键不变量（15/16 号计划确立）：高亮与松手跳转共用 _indexFromGlobalY。
    // 手指没动但 offset 变了，该换算结果会变；不重算就会"面板在滚、高亮卡住"，
    // 且松手跳到错的消息。仅在值真变化时 setState，避免每帧无谓重建。
    final finger = _dragCurrentGlobal;
    if (finger == null) return;
    final hover = _indexFromGlobalY(finger.dy, _cachedIndexEntries);
    if (hover != _dragHoverIndex) {
      setState(() => _dragHoverIndex = hover);
    }
  }

  /// 面板条目点击：跳到对应消息并关闭面板。
  ///
  /// 只有"目标已在可见区间"时才用 scrollTo 做动画：fork 版
  /// ScrollablePositionedList 把 primary/secondary 两个内部列表塞进同一个
  /// ScrollController，scrollTo 的远距离过渡分支会让一个 ScrollController 绑出
  /// 两个 ScrollPosition，随后读 .offset 命中 Flutter 的单 position 断言。
  /// 远距离一律退化成 jumpTo（瞬时落位，无动画，但不会崩）。
  void _jumpToIndexEntry(_IndexEntry entry) {
    _pauseFollowing();
    if (!_itemScrollController.isAttached || _listItemCount <= 0) {
      _closeIndexPanel();
      return;
    }
    final target = entry.index.clamp(0, _listItemCount - 1);
    final visible = _itemPositionsListener.itemPositions.value
        .any((p) => p.index == target);
    if (visible) {
      _itemScrollController.scrollTo(
        index: target,
        alignment: 0.05,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    } else {
      _itemScrollController.jumpTo(index: target, alignment: 0.05);
    }
    _closeIndexPanel();
  }

  /// 输入框上方常驻的结构化标签行：展示本次待发送选中项 + 已生效的长期状态。
  /// 两者皆无时不占位（返回 SizedBox.shrink），不改变无标签场景下的输入区布局。
  /// chip 不接受文本输入、无法用退格键从中间删改，只能点击整体移除。
  Widget _buildPendingTagRow(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final visibleSourceTagNames = _visibleSourceTagNames;
    final pendingSourceNames = _sourceByTagName.entries
        .where((entry) =>
            visibleSourceTagNames.contains(entry.key) &&
            _selectedSourceChips.contains(entry.value))
        .map((entry) => entry.key)
        .toList();
    final persistentTagNames = _persistentPromptTagNames();
    final persistentSources = _persistentAllowedSources();
    final persistentSourceNames = _sourceByTagName.entries
        .where((entry) =>
            visibleSourceTagNames.contains(entry.key) &&
            persistentSources.contains(entry.value))
        .map((entry) => entry.key)
        .toList();
    final persistentLocalOnly = _controller?.effectiveLocalOnly ?? false;

    final hasPending = _selectedTagChips.isNotEmpty ||
        pendingSourceNames.isNotEmpty ||
        _selectedLocalOnly ||
        _selectedSearchByImage;
    final hasPersistent = persistentTagNames.isNotEmpty ||
        persistentSourceNames.isNotEmpty ||
        persistentLocalOnly;
    if (!hasPending && !hasPersistent) return const SizedBox.shrink();
    const bottomGap = SizedBox(height: 4);

    Widget buildChip({
      required String label,
      required VoidCallback onRemove,
      required bool persistent,
    }) {
      return InputChip(
        label: Text(label),
        onDeleted: onRemove,
        deleteIcon: const Icon(Icons.close, size: 16),
        visualDensity: VisualDensity.compact,
        backgroundColor:
            persistent ? Colors.transparent : colorScheme.primaryContainer,
        side: persistent
            ? BorderSide(color: colorScheme.outline.withValues(alpha: 0.6))
            : BorderSide.none,
        shape: const StadiumBorder(),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
          child: Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final name in _selectedTagChips)
                buildChip(
                  label: '#$name',
                  onRemove: () =>
                      setState(() => _selectedTagChips.remove(name)),
                  persistent: false,
                ),
              for (final name in pendingSourceNames)
                buildChip(
                  label: '#$name',
                  onRemove: () => setState(
                    () => _selectedSourceChips.remove(_sourceByTagName[name]),
                  ),
                  persistent: false,
                ),
              if (_selectedLocalOnly)
                buildChip(
                  label: '#$aiLocalOnlyScopeTagName',
                  onRemove: () => setState(() => _selectedLocalOnly = false),
                  persistent: false,
                ),
              if (_selectedSearchByImage)
                buildChip(
                  label: '#$aiSearchByImageTagName',
                  onRemove: () =>
                      setState(() => _selectedSearchByImage = false),
                  persistent: false,
                ),
              for (final name in persistentTagNames)
                buildChip(
                  label: '#$name',
                  onRemove: _clearPersistentPromptTags,
                  persistent: true,
                ),
              if (persistentSourceNames.isNotEmpty)
                buildChip(
                  label:
                      '来源：${persistentSourceNames.map((n) => '#$n').join(' ')}',
                  onRemove: _clearPersistentSources,
                  persistent: true,
                ),
              if (persistentLocalOnly)
                buildChip(
                  label: '#$aiLocalOnlyScopeTagName',
                  onRemove: _clearPersistentLocalOnly,
                  persistent: true,
                ),
            ],
          ),
        ),
        bottomGap,
      ],
    );
  }

  Widget _buildPromptPanel(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final tags = _loadPromptTagOptions();
    final selectedSources = _selectedSourceTagNames();
    final persistentTagNames = _persistentPromptTagNames();
    final persistentSources = _persistentAllowedSources();
    final persistentLocalOnly = _controller?.effectiveLocalOnly ?? false;
    final visibleSourceTagNames = _visibleSourceTagNames;
    final persistentSourceLabels = _sourceByTagName.entries
        .where((entry) =>
            visibleSourceTagNames.contains(entry.key) &&
            persistentSources.contains(entry.value))
        .map((entry) => '#${entry.key}')
        .join('  ');
    // 15轮09号计划：点过「已了解」后这张说明卡片永久不再渲染（长期状态机制不变）。
    final cardDismissed =
        appdata.settings[aiPersistentCardDismissedSettingIndex] == '1';

    return SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.tag, color: colorScheme.primary),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  '提示词标签',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
              const Text('长期生效', style: TextStyle(fontSize: 12)),
              Switch(
                value: _isPromptTagsLongTermEnabled,
                onChanged: _setPromptTagsLongTermEnabled,
              ),
            ],
          ),
          Text(
            _isPromptTagsLongTermEnabled
                ? '新选择会写入当前会话；关闭开关不会删除已有长期状态。'
                : '新选择仅对本次完整回复和工具循环有效。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (!cardDismissed &&
              (persistentTagNames.isNotEmpty ||
                  persistentSources.isNotEmpty ||
                  persistentLocalOnly)) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: colorScheme.secondaryContainer.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      const Expanded(
                        child: Text(
                          '当前会话长期状态',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 0,
                          ),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          textStyle: const TextStyle(fontSize: 11),
                        ),
                        onPressed: _dismissPersistentStateCard,
                        child: const Text('已了解'),
                      ),
                    ],
                  ),
                  if (persistentTagNames.isNotEmpty)
                    Text(
                      persistentTagNames.map((name) => '#$name').join('  '),
                      style: const TextStyle(fontSize: 12),
                    ),
                  if (persistentSourceLabels.isNotEmpty)
                    Text(
                      '来源：$persistentSourceLabels',
                      style: const TextStyle(fontSize: 12),
                    ),
                  if (persistentLocalOnly)
                    const Text(
                      '范围：#$aiLocalOnlyScopeTagName（仅本地/远程库，不联网）',
                      style: TextStyle(fontSize: 12),
                    ),
                  Wrap(
                    spacing: 4,
                    children: [
                      if (persistentTagNames.isNotEmpty)
                        TextButton.icon(
                          onPressed: _clearPersistentPromptTags,
                          icon: const Icon(Icons.clear_all, size: 16),
                          label: const Text('清除长期提示'),
                        ),
                      if (persistentSources.isNotEmpty)
                        TextButton.icon(
                          onPressed: _clearPersistentSources,
                          icon: const Icon(Icons.public, size: 16),
                          label: const Text('恢复全部来源'),
                        ),
                      if (persistentLocalOnly)
                        TextButton.icon(
                          onPressed: _clearPersistentLocalOnly,
                          icon: const Icon(Icons.wifi, size: 16),
                          label: const Text('取消仅本地'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Text('来源', style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              FilterChip(
                label: const Text('默认/全部来源'),
                selected: selectedSources.isEmpty,
                onSelected: (_) => _selectAllSources(),
              ),
              FilterChip(
                label: const Text('#$aiLocalOnlyScopeTagName'),
                tooltip: '仅查本地设备库与已连接的远程库快照，不联网；'
                    '与来源选择同时选中时以本地限定为准',
                selected: _selectedLocalOnly,
                onSelected: (_) => _toggleLocalOnlyTag(),
              ),
              FilterChip(
                label: const Text('#$aiSearchByImageTagName'),
                tooltip: '对本次发送的图片执行以图搜源（soutubot）',
                selected: _selectedSearchByImage,
                onSelected: (_) => _toggleSearchByImageTag(),
              ),
              for (final name in visibleSourceTagNames)
                FilterChip(
                  label: Text('#$name'),
                  selected: selectedSources.contains(name),
                  onSelected: (_) => _toggleSourceTag(name),
                ),
            ],
          ),
          const Divider(height: 24),
          Text('普通标签', style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 6),
          if (tags.isEmpty)
            Text(
              '暂无普通标签，请在 AI 设置中添加。',
              style: Theme.of(context).textTheme.bodySmall,
            )
          else
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final tag in tags)
                  FilterChip(
                    tooltip: tag.prompt,
                    label: Text('#${tag.name}'),
                    selected: _selectedTagChips.contains(tag.name),
                    onSelected: (_) => _togglePromptTag(tag.name),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  @override
  void deactivate() {
    // 13号计划（Fix C）：切 tab / 被其他路由覆盖时保存阅读位置。
    // deactivate() 在 Widget 从树中移除之前调用，此时 ScrollController 仍
    // attached（列表尚未 unmount），_saveScrollOffset() 能正确读到位置。
    // dispose() 时 ScrollController 已经 detached，读不到位置，因此挪到这里。
    _saveScrollOffset();
    // 113 号计划（D8）：切 tab / 被覆盖时展开态不保留（不持久化）。
    //
    // ⚠️ 这里**不能** setState：deactivate 可能发生在构建阶段（路由 pop 时
    // `_InactiveElements._deactivateRecursively` 会在 buildScope 里递归失活），
    // 对已进入构建阶段的页面 markNeedsBuild 会直接断言
    // 「setState() or markNeedsBuild() called during build」。
    // 只停动画、清状态字段即可：`StatefulElement.activate()` 会 markNeedsBuild，
    // 页面重新激活时按普通态重建（展开面板层整层不构建）。
    _composerExpandController.stop();
    _clearComposerExpansionState();
    super.deactivate();
  }

  @override
  void dispose() {
    _invalidateConversationLoad();
    _clearPromptPanelState();
    // 15号计划：面板可见时挂着 itemPositions 监听，销毁前摘掉。
    // _itemPositionsListener 是 State 字段，会随 State 一起回收，因此这里不是
    // 防内存泄漏，而是防"列表 unmount 过程中 fork 仍上报一次位置"时回调进
    // 已销毁的 State（_onVisibleItemsChanged 里的 mounted 判定是第二道闸）。
    if (_indexPanelVisible) {
      _itemPositionsListener.itemPositions
          .removeListener(_onVisibleItemsChanged);
      _indexPanelVisible = false;
    }
    // 17号计划步骤 7：边缘自动滚动的 Ticker 必须在 super.dispose() 之前停掉并回收
    // ——SingleTickerProviderStateMixin.dispose() 会断言"Ticker 不得仍处于 active"。
    _stopEdgeAutoScroll();
    _edgeScrollTicker?.dispose();
    _edgeScrollTicker = null;
    _promptTagSettings.removeListener(_onPromptTagSettingsUpdate);
    ComicSource.availabilityChanges.removeListener(_onSourceVisibilityChanged);
    // 111 号计划：页面销毁前摘掉侧栏的本地历史条目——dispose 阶段
    // ModalRoute.of 已不可用，只能靠登记时缓存的 route 引用；条目残留会让
    // 用户下一次按返回时多吞一次事件。注意这里不走 _closeDrawer()（不再动画）。
    final drawerEntry = _drawerHistoryEntry;
    _drawerHistoryEntry = null;
    if (drawerEntry != null) {
      _drawerHostRoute?.removeLocalHistoryEntry(drawerEntry);
    }
    _drawerButtonFocus.dispose();
    _drawerController
      ..removeStatusListener(_onDrawerStatusChanged)
      ..dispose();
    // 下面只摘除监听、不 dispose controller：否则若该轮 _runLoop() 仍在跑，
    // 之后的 notifyListeners 会命中 ChangeNotifier 的 disposed-assert，
    // 导致该轮对话被中断/丢失。
    _controller?.removeListener(_onControllerUpdate);
    _followTimer?.cancel();
    // 113 号计划：展开面板的控制器 / 专用队列滚动控制器随页面回收。
    // 这里不再 setState（_resetComposerExpansion 默认 notify: false），
    // 只把状态归零，避免任何监听在 disposed 的 controller 上再触发。
    _resetComposerExpansion();
    _composerExpandCurve.dispose();
    _composerExpandController.dispose();
    _expandedQueuedScrollController.dispose();
    _inputController.dispose();
    _scrollController.dispose();
    _queuedScrollController.dispose();
    _panelScrollController.dispose();
    super.dispose();
  }

  void _onControllerUpdate() {
    setState(() {});
    _promptPanelEntry?.markNeedsBuild();
    // Finding 2 修复：不再直接调 _applyPendingScroll()，改为 _schedulePendingScroll()。
    // 去重设计保证一帧内只有一个 postFrame 在途，预算计数与 extentSettled 判定
    // 都在真实帧边界推进，消除"同一布局帧被累计两次"的误判。
    // 作用等同于原来的"补一次落位"：若有 pending 且 postFrame 还没排上，这里
    // 会排一个；若已在途，dedup 直接 return。
    if (_hasPendingScroll) _schedulePendingScroll();
    _scheduleFollowToBottom();
  }

  /// 跟随最新时把视口收敛到底部：100ms 去抖 + 200ms 动画。
  ///
  /// controller 内容更新与输入区高度过渡（800ms）都会触发；同一时间去抖，
  /// 过渡期间每一帧重置，过渡结束后只补一次。用户拖走（[_followLatest] 为
  /// false）或还有 pending 落位时不参与。
  void _scheduleFollowToBottom() {
    if (!_followLatest ||
        _hasPendingScroll ||
        !_scrollController.hasClients ||
        (_followTimer?.isActive ?? false)) {
      return;
    }
    final owner = _controller;
    // Coalesce deltas and recheck ownership/follow state when layout is ready.
    // A user drag cancels this timer immediately, even within 200dp of the end.
    _followTimer = Timer(const Duration(milliseconds: 100), () {
      if (!mounted ||
          !identical(owner, _controller) ||
          !_followLatest ||
          _hasPendingScroll ||
          !_scrollController.hasClients) {
        return;
      }
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    });
  }

  void _pauseFollowing() {
    _followTimer?.cancel();
    if (!_followLatest) return;
    setState(() => _followLatest = false);
  }

  /// 输入区高度过渡（800ms）期间逐帧变化：跟随最新时把贴底动作去抖到
  /// 「高度不再变化」之后。
  ///
  /// 输入区变矮 → 消息区视口变高 → 可滚动范围同量增大；[_followTimer] 原本
  /// 只由 controller 内容更新驱动，过渡期间它可能已经落在旧底部，之后视口
  /// 继续长高就停在离底部一截的位置。这里每一帧重置去抖定时器，过渡停下来
  /// 100ms 后走同一条 `animateTo(maxScrollExtent)` 贴底路径（复用成熟逻辑，
  /// 不自己猜 max——懒加载列表的 extent 是逐帧估算值）。用户翻历史时不介入。
  void _followBottomAfterComposerResize() {
    if (!_followLatest || _hasPendingScroll || !mounted) return;
    _followTimer?.cancel();
    _scheduleFollowToBottom();
  }

  /// 普通输入区高度变化回调（D4 门控）。
  ///
  /// 展开态与收起动画期间一律不回调：此时普通输入区被等高占位替代、面板是
  /// 覆盖层，消息区视口并没有真的变化，把它当成「输入区变高/变矮」去贴底
  /// 会造成多余的 `animateTo`，动画期间更不能 `jumpTo`（懒加载列表的
  /// `maxScrollExtent` 是估算值，会过冲）。
  void _onComposerHeightChanged() {
    if (_composerExpanded) return;
    _followBottomAfterComposerResize();
  }

  bool _onMessageScroll(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    final scrollStartedByUser = notification is ScrollStartNotification &&
        notification.dragDetails != null;
    if (scrollStartedByUser ||
        (notification is UserScrollNotification &&
            notification.direction != ScrollDirection.idle)) {
      _userScrollInProgress = true;
      _pauseFollowing();
    }
    // 111 号计划 v8：消息区竖向手势联动底栏跟手与浮动标题显隐。
    // 必须放在下面「_userScrollInProgress 置 false」之前——ScrollEnd 也要收尾。
    _syncChromeWithScroll(
      notification,
      scrollStartedByUser: scrollStartedByUser,
    );
    if (notification is ScrollEndNotification &&
        _userScrollInProgress &&
        !_hasPendingScroll) {
      _userScrollInProgress = false;
      final atBottom = notification.metrics.extentAfter <= 24;
      if (atBottom != _followLatest) setState(() => _followLatest = atBottom);
    }
    return false;
  }

  /// 111 号计划 v8：把消息区竖向手势翻译成「底栏跟手 + 浮动标题显隐」。
  ///
  /// 只认用户**手指拖动**：`_userScrollInProgress` 为真，或本次 ScrollStart 带
  /// `dragDetails`。程序性滚动（贴底跟随的 animateTo、恢复历史位置的 jumpTo）
  /// 同样会发出 ScrollStart/ScrollUpdate/ScrollEnd，必须排除，否则自动收敛会把
  /// 底栏拽起来、标题忽隐忽现（dragDetails == null 一律不算跟手）。
  ///
  /// 位移取两类通知（对齐 v8 预览 `preview.dart:215-231`）：
  /// * ScrollUpdateNotification：正常滚动；
  /// * OverscrollNotification：手指拖到边界后滚动位置不再变化，Flutter 只发
  ///   Overscroll（带 dragDetails）不发 ScrollUpdate。缺这一支时底栏在滚动边界
  ///   就断链（M1「滚动边界也可唤出」）。
  ///
  /// 收尾只做一次：ScrollEnd 与 pointer-up / 兜底手势的 onEnd 都会走
  /// [_finishChromeGestureDrag]，用 [_bottomBarDragActive] 去重；程序性滚动的
  /// ScrollEnd 不向桥发 end（加载期会连发多次，避免把宿主吸附打断）。
  void _syncChromeWithScroll(
    ScrollNotification notification, {
    required bool scrollStartedByUser,
  }) {
    if (notification is ScrollEndNotification) {
      _finishChromeGestureDrag();
      // 累计距离必须清零：被打断的手势（滚动中 controller 重建等）会把状态
      // 残留到下一次；用户手势之外不会累计，清零无副作用。
      _chromeScrollDistance = 0;
      return;
    }
    if (!_userScrollInProgress && !scrollStartedByUser) return;
    if (notification is ScrollStartNotification) {
      if (!scrollStartedByUser) return;
      _beginChromeGestureDrag();
      return;
    }
    final double? scrollDelta;
    if (notification is ScrollUpdateNotification) {
      // 惯性滚动（dragDetails == null）不算跟手：位移会随惯性继续增长，底栏和
      // 标题会跟着甩出去；v8 预览同样只取 dragDetails.delta。
      if (notification.dragDetails == null) return;
      scrollDelta = notification.scrollDelta;
    } else if (notification is OverscrollNotification) {
      final dragDetails = notification.dragDetails;
      // 惯性回弹同样不带 dragDetails，排除。
      if (dragDetails == null) return;
      // 预览累计手指位移（向上为负），本页累计 scrollDelta（内容向上滚为正），
      // 二者互为相反数：取负换算后走与 ScrollUpdate 相同的累计逻辑。
      scrollDelta = -dragDetails.delta.dy;
    } else {
      return;
    }
    if (scrollDelta == null) return;
    // 兜底：个别时序下 Overscroll 可能先于 ScrollStart 到（例如 canDrag 被
    // 尺寸变化重新打开的那一帧），没 begin 过就先补一次，避免 update 被桥的
    // 「未 begin 不跟手」守卫吞掉；已 begin 时幂等。
    _beginChromeGestureDrag();
    _applyChromeScrollDelta(scrollDelta);
  }

  /// 底栏跟手：开始（幂等，可由 ScrollStart / Overscroll 兜底 / 页面兜底手势调用）。
  void _beginChromeGestureDrag() {
    if (_bottomBarDragActive) return;
    _bottomBarDragActive = true;
    _chromeScrollDistance = 0;
    StateController.findOrNull<AiMainNavBridge>()?.beginBottomBarDrag();
  }

  /// 把一次内容滚动位移翻译成「底栏跟手 + 浮动标题显隐」。
  ///
  /// [scrollDelta] 符号与 `ScrollUpdateNotification.scrollDelta` 一致：内容向上
  /// 滚动（手指上移、浏览更新内容）为正，向下滚回历史为负。
  void _applyChromeScrollDelta(double scrollDelta) {
    if (scrollDelta == 0) return;
    // 底栏跟手与拖动位移同量纲「向上为负」：scrollDelta > 0 表示内容向上滚
    // （浏览更新内容），对应底栏升起，故取负。
    StateController.findOrNull<AiMainNavBridge>()
        ?.updateBottomBarDrag(-scrollDelta);
    _chromeScrollDistance += scrollDelta;
    // abs() 不足 18 不切换，避免轻微抖动让标题闪烁。
    if (_chromeScrollDistance.abs() < 18) return;
    // v8 换号：内容向下滚回历史（scrollDelta < 0）显示标题，向上滚（浏览更新
    // 内容 / 拉起底栏）隐藏标题。只在值真的变化时 setState。
    final showTitle = _chromeScrollDistance < 0;
    if (showTitle != _showConversationTitle) {
      setState(() => _showConversationTitle = showTitle);
    }
  }

  /// 底栏跟手：收尾（幂等）。
  ///
  /// 由 ScrollEnd、消息区 Listener 的 pointer-up/cancel、兜底竖向手势的
  /// onEnd/onCancel 三处调用；[_bottomBarDragActive] 保证同一次手势只向桥发
  /// 一次 end（否则宿主会多做一次吸附判定）。
  void _finishChromeGestureDrag() {
    if (!_bottomBarDragActive) return;
    _bottomBarDragActive = false;
    StateController.findOrNull<AiMainNavBridge>()?.endBottomBarDrag();
    _chromeScrollDistance = 0;
  }

  /// 消息列表当前是否「完全不可滚动」——短会话内容不足一屏时 min == max。
  ///
  /// 短会话下 Flutter 的 Scrollable 可能根本没装上竖向拖拽识别器：
  /// `setCanDrag` 只在 `applyNewDimensions` 里按 `physics.shouldAcceptUserOffset`
  /// 重算，而本 fork 的列表在短会话里先以 pixels = 0 / min == max 完成首帧布局
  /// （此时判定不可拖），随后 pending 落位用 jumpTo 把 pixels 钉到负 extent，
  /// 尺寸没再变，canDrag 就一直保持 false——竖向拖拽不进手势竞技场，
  /// ScrollStart / Overscroll 都不会发。这时只能由页面自己的兜底手势补（M1）。
  ///
  /// 页面卸载后 `_scrollController` 没有 client，此时按「可拖」处理，让空会话
  /// 引导页也能跟手（没有列表与它竞争）。
  bool get _messageListCannotScroll {
    if (!_scrollController.hasClients) return true;
    final position = _scrollController.position;
    // 用容差而不是 ==：extent 是布局算出来的 double，短会话理论上 min == max，
    // 但夹具/字体差异可能带来亚像素误差，容差避免把「不可滚动」误判成可滚动。
    return (position.maxScrollExtent - position.minScrollExtent).abs() < 0.5;
  }

  /// 兜底竖向手势开始：与 ScrollStart 同一入口（幂等）。
  void _onChromeSwipeStart(DragStartDetails details) {
    _beginChromeGestureDrag();
  }

  /// 兜底竖向手势跟手：手指位移换算成 scrollDelta 后复用同一套累计/阈值。
  void _onChromeSwipeUpdate(DragUpdateDetails details) {
    if (!_bottomBarDragActive) return;
    // 手指位移向上为负；scrollDelta 语义内容向上为正，取负换算。
    _applyChromeScrollDelta(-details.delta.dy);
  }

  /// 异步补当前会话标题（`AiConversationStore.loadIndex()` 无同步 API）。
  ///
  /// 失败/索引里没有该 id 时保持现状（浮动标题不渲染），不抛错：标题只是展示
  /// 层，不能因为读索引失败影响会话加载。期间若用户已切到别的会话则丢弃结果。
  Future<void> _loadConversationTitle(String id) async {
    try {
      final index = await AiConversationStore.loadIndex();
      if (!mounted || _controller?.conversationId != id) return;
      for (final meta in index) {
        if (meta.id != id) continue;
        setState(() => _conversationTitle = meta.title);
        return;
      }
    } catch (_) {
      // 索引读取失败：浮动标题保持不渲染即可，不影响会话本体。
    }
  }

  Widget _buildEmptyGuide(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final dimColor = colorScheme.onSurface.withValues(alpha: 0.4);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.auto_awesome, size: 48, color: dimColor),
            const SizedBox(height: 16),
            Text(
              'AI 助手',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: colorScheme.onSurface.withValues(alpha: 0.5),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '当前对话的上下文在本次会话中保留，\n关闭对话或清空后重置。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: dimColor),
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                _buildExampleChip(context, '我有没有下过 XXX'),
                _buildExampleChip(context, '帮我搜索 XXX'),
                _buildExampleChip(context, '我收藏过 XXX 吗'),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildExampleChip(BuildContext context, String text) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        border: Border.all(
          color: colorScheme.outline.withValues(alpha: 0.4),
        ),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Text(
        '「$text」',
        style: TextStyle(
          fontSize: 12,
          color: colorScheme.onSurface.withValues(alpha: 0.5),
        ),
      ),
    );
  }

  /// 15轮03号计划：唤起系统选图器，把所选图片加入待发附件（上限 4 张/条，
  /// 限制单请求 base64 体积：4×1.5MB≈8MB）。
  Future<void> _pickAttachments() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.image,
      allowMultiple: true,
    );
    if (result == null || !mounted) return;
    final paths = result.files.map((f) => f.path).whereType<String>().toList();
    var overflow = false;
    setState(() {
      overflow = mergePendingAiAttachmentSelection(_pendingAttachments, paths);
    });
    if (overflow && mounted) {
      // ⚠️ 严禁 showToast（本项目是 no-op 空实现），提示一律走 SnackBar
      // （先例 lib/pages/local_library_page.dart:81）。
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('每条消息最多发送 4 张图片'.tl)),
      );
    }
  }

  /// 输入框上方的待发附件缩略图行；无附件时不占位（同 _buildPendingTagRow 约定）。
  Widget _buildPendingAttachmentRow(BuildContext context) {
    if (_pendingAttachments.isEmpty) return const SizedBox.shrink();
    return SizedBox(
      // 113 号计划：附件行在普通输入区与展开面板底部都会出现，测试用
      // 这个 key 断言「布局切换后草稿附件仍在」。
      key: const ValueKey('ai-composer-attachments'),
      height: 64,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
        itemCount: _pendingAttachments.length,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (context, i) {
          final path = _pendingAttachments[i];
          return Stack(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.file(
                  File(path),
                  width: 56,
                  height: 56,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => Container(
                    width: 56,
                    height: 56,
                    color:
                        Theme.of(context).colorScheme.surfaceContainerHighest,
                    child: const Icon(Icons.broken_image_outlined),
                  ),
                ),
              ),
              Positioned(
                // 右上角 × 删除
                top: 0,
                right: 0,
                child: GestureDetector(
                  onTap: () => setState(() => _pendingAttachments.removeAt(i)),
                  child: Container(
                    width: 16,
                    height: 16,
                    decoration: BoxDecoration(
                      // surface 底色确保深浅图上都可见
                      color: Theme.of(context).colorScheme.surface,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: Theme.of(context)
                            .colorScheme
                            .outline
                            .withValues(alpha: 0.4),
                      ),
                    ),
                    child: const Icon(Icons.close, size: 12),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _send({bool steer = false}) async {
    // 防止准备阶段重复提交；接受后的等待队列和模型生成由 controller 管理。
    if (_sendInFlight) return;
    final owner = _controller;
    if (owner == null || owner.isDisposed) return;
    final ownerId = owner.conversationId;
    final inputSnapshot = _inputController.text;
    final text = inputSnapshot.trim();
    // Only typed text enables submission here; attachments/tags stay drafts.
    if (text.isEmpty) return;
    final submission = ++_composerSubmissionSerial;
    final resetSourceRestriction = _resetSourceRestriction;
    final structuredSources = Set<String>.from(_selectedSourceChips);
    final localOnlyRequested = _selectedLocalOnly;
    final searchByImageRequested = _selectedSearchByImage;
    final selectedNames = Set<String>.from(_selectedTagChips);
    final pendingSnapshot = List<String>.from(_pendingAttachments);
    setState(() => _sendInFlight = true);
    var preparationReleased = false;
    void releasePreparation() {
      if (preparationReleased) return;
      preparationReleased = true;
      if (mounted) {
        setState(() => _sendInFlight = false);
      } else {
        _sendInFlight = false;
      }
    }

    try {
      // initState 中的初始化是异步的；发送前等待同一个 pending future，避免用户
      // 刚进入页面就发送时读到空标签列表或错误的长期生效开关。
      await _promptTagSettings.initialize();
      if (owner.isDisposed || owner.conversationId != ownerId) return;
      // 初始化会以可观察阻断态正常完成，发送必须在触碰草稿或附件前确认就绪。
      if (!_promptTagSettings.isInitialized) {
        if (mounted &&
            identical(_controller, owner) &&
            submission == _composerSubmissionSerial) {
          final reason = _promptTagSettings.defaultsMigrationBlockedReason ??
              '提示词标签尚未就绪'.tl;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('$reason\n'
                  '${'设置尚未就绪，草稿已保留；请前往设置 → AI → 提示词标签查看错误。'.tl}'),
            ),
          );
        }
        return;
      }
      // 结构化选中集合：面板点选的普通标签/来源/本地限定，与手输文本里的 #标签名
      // 并行合并，由 AiConversationController.send() 内部统一去重（结构化选中 ∪ 文本识别）。
      // 15轮05号计划：在 _clearPromptPanelState() 之前冻结（照上方冻结惯例）。
      final availableTags = _promptTagSettings.promptTags;
      final selectedPromptTags = availableTags
          .where((tag) => selectedNames.contains(tag.name))
          .toList();
      // 15轮03号计划：先压缩落盘，失败则输入与待发附件均原样保留。
      var attachmentRelativePaths = const <String>[];
      if (pendingSnapshot.isNotEmpty) {
        try {
          attachmentRelativePaths =
              await persistAiAttachments(ownerId ?? '', pendingSnapshot);
        } catch (e) {
          if (mounted) {
            // ⚠️ 严禁 showToast（no-op），见 _pickAttachments 处说明。
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('${'图片处理失败'.tl}：$e')),
            );
          }
          return; // 输入与待发附件均原样保留
        }
        if (owner.isDisposed || owner.conversationId != ownerId) {
          await deleteAiAttachmentFiles(attachmentRelativePaths);
          return;
        }
      }

      final ownsComposer = mounted && identical(_controller, owner);
      final clearedInput =
          ownsComposer && _inputController.text == inputSnapshot;
      if (clearedInput) {
        _clearPromptPanelState();
        _inputController.clear();
        _draftsByConversationId.remove(ownerId ?? '');
      }
      if (ownsComposer && listEquals(_pendingAttachments, pendingSnapshot)) {
        setState(() => _pendingAttachments.clear());
      }
      final revisionAtDispatch = _composerDraftRevision;
      final sending = owner.send(
        text,
        availablePromptTags: availableTags,
        selectedPromptTags: selectedPromptTags,
        allowedSearchSources:
            structuredSources.isEmpty ? null : structuredSources,
        resetSourceRestriction: resetSourceRestriction,
        persistSelections: _promptTagSettings.longTermEnabled,
        localOnly: localOnlyRequested,
        searchByImage: searchByImageRequested,
        attachmentPaths: attachmentRelativePaths,
        queueIfBusy: !steer,
        steerIfBusy: steer,
      );
      // send runs synchronously until its first await and accepts busy work into
      // its own queue. Its Future can outlive multiple rounds, so preparation
      // owns this lock only until dispatch, never until model completion.
      releasePreparation();
      final sent = await sending;
      if (!sent) {
        // OCR 失败等未入列场景：删除本次落盘文件防重复，恢复输入与附件供重试。
        await deleteAiAttachmentFiles(attachmentRelativePaths);
        if (mounted &&
            identical(_controller, owner) &&
            !owner.isDisposed &&
            owner.conversationId == ownerId &&
            submission == _composerSubmissionSerial &&
            revisionAtDispatch == _composerDraftRevision &&
            clearedInput) {
          setState(() {
            if (_selectedTagChips.isEmpty &&
                _selectedSourceChips.isEmpty &&
                !_selectedLocalOnly &&
                !_selectedSearchByImage &&
                !_resetSourceRestriction) {
              _selectedTagChips.addAll(selectedNames);
              _selectedSourceChips.addAll(structuredSources);
              _resetSourceRestriction = resetSourceRestriction;
              _selectedLocalOnly = localOnlyRequested;
              _selectedSearchByImage = searchByImageRequested;
            }
            if (_pendingAttachments.isEmpty) {
              _pendingAttachments.addAll(pendingSnapshot);
            }
            if (_inputController.text.isEmpty && text.isNotEmpty) {
              _inputController.text = text;
              _saveDraft();
            }
          });
        }
      }
    } finally {
      releasePreparation();
    }
  }

  /// 112 号计划：渲染项构建入口。
  ///
  /// 折叠开关（设置 192）与「显示思考过程」（设置 188）都从 appdata 现读；
  /// [foldEnabled] 由调用方传入，保证 build 与 [_itemCountOf] 用的是同一个值
  /// （否则渲染快照与 itemCount 会不一致，clamp / 落位会错位）。
  List<_DisplayItem> _buildDisplayItems(
    List<AiChatMessage> messages, {
    required bool foldEnabled,
    AiChatMessage? streamingMessage,
  }) =>
      _buildDisplayItemsForLayout(
        messages,
        foldEnabled: foldEnabled,
        reasoningVisible: appdata.settings[aiShowReasoningSettingIndex] == '1',
        streamingMessage: streamingMessage,
      );

  /// 输入区高度过渡时长（变高 / 变矮都走它）。
  ///
  /// 用户明确指定 800ms（v8 输入区外观对齐轮），不要随手改成 200/300ms。
  static const Duration _kComposerResizeDuration =
      Duration(milliseconds: 800);

  /// 展开 / 收起输入面板的过渡时长（D7：用户指定的 800ms）。
  ///
  /// 与 [_kComposerResizeDuration] 同值但是**独立常量**：一个是「编辑器自身
  /// 变高」，一个是「布局切换」，语义不同，不要合并成一个。
  static const Duration _kComposerExpandDuration = Duration(milliseconds: 800);

  /// 展开面板顶部圆角，与普通外壳的 18 保持一致。
  static const double _kComposerPanelRadius = 18;

  /// 输入框内右上角「展开输入」按钮：28×28 圆形浅底，距输入区上/右各 2。
  ///
  /// 113 号计划第 2 轮（2026-12-14 用户真机反馈）：入口从发送按钮右侧移进
  /// 输入框右上角（QQ 式），且只在输入达到 [_kComposerExpandMinLines] 行时
  /// 出现；不再在 Row 里占 28 宽。
  static const double _kComposerExpandButtonSize = 28;
  static const double _kComposerExpandButtonInset = 2;

  /// 展开按钮出现的行数阈值：空输入与 1–3 行都不显示，≥4 行才显示。
  static const int _kComposerExpandMinLines = 4;

  /// 普通态输入框右侧内边距：为右上角展开按钮让位（右距 2 + 按钮 28 +
  /// 间隙 6 = 36），文字不会被按钮盖住，且按钮显隐不改变换行宽度。
  static const double _kComposerInputRightPaddingNormal = 36;

  /// 展开态输入框右侧内边距：面板内没有展开按钮，仍保留 12（左右视觉由
  /// 面板外层 16 留白负责）。
  static const double _kComposerInputRightPaddingExpanded = 12;

  /// 展开面板右上角收起按钮的点击区尺寸（圆形浅底 + 向下箭头）。
  static const double _kComposerPanelCloseButtonSize = 32;

  /// 输入框上下内边距，必须与 TextField 的 `contentPadding.vertical` 一致：
  /// `_composerInputMaxHeight` 用它把「行数」换算成输入区的实际像素高度。
  static const double _kComposerInputVerticalPadding = 12;

  /// 普通模式输入区最多显示的行数：5 整行 + 第 6 行半行（QQ 输入框式）。
  static const double _kComposerInputMaxLines = 5.5;

  /// 键盘弹出 / 可用高度不足 500 时的紧凑模式上限：3 行。
  static const double _kComposerCompactMaxLines = 3;

  /// body 可用高度低于它时，输入区只保留 1 行（横屏 + 键盘 + 2x 字号这类
  /// 极端组合；再让输入区显示 2–3 行会把消息区和队列行挤到溢出）。
  static const double _kComposerTinyBodyHeight = 260;

  /// 输入区最大高度：按 bodyLarge 的实际字号 × 行高换算，不写死像素。
  ///
  /// 文本缩放来自 `MediaQuery.textScalerOf`，行高随缩放一起放大；只限制
  /// 「显示高度」，超出部分由 TextField 自己在内部滚动，不会无限长高。
  /// [bodyHeight] 是 body 的实际可用高度：横屏 + 键盘 + 大字号叠加时可用高度
  /// 可能不到 200px，此时只留 1 行，防止输入区把下方队列行挤出屏幕。
  double _composerInputMaxHeight(
    BuildContext context,
    bool compactComposer, {
    double? bodyHeight,
  }) {
    final style = Theme.of(context).textTheme.bodyLarge;
    final fontSize = style?.fontSize ?? 16;
    final lineHeight = MediaQuery.textScalerOf(context).scale(fontSize) *
        (style?.height ?? 1.4);
    final maxLines = bodyHeight != null && bodyHeight < _kComposerTinyBodyHeight
        ? 1.0
        : (compactComposer ? _kComposerCompactMaxLines : _kComposerInputMaxLines);
    return lineHeight * maxLines + _kComposerInputVerticalPadding * 2;
  }

  Widget _buildSendButton() => ValueListenableBuilder<TextEditingValue>(
        valueListenable: _inputController,
        builder: (context, value, _) {
          final hasText = value.text.trim().isNotEmpty;
          final active = _controller!.isLoading ||
              _controller!.pendingDownload != null ||
              _controller!.queuedCount > 0;
          final showPause = active && !hasText;
          return Tooltip(
            message: showPause ? '停止生成' : (hasText ? '点按发送，长按立即引导' : '发送'),
            child: FilledButton(
              key: const ValueKey('ai-message-send'),
              // v8 预览：圆形箭头按钮（40 视觉圆 + M3 默认 48 点击区），
              // 生成中原地换成停止图标；长按立即引导仍走 ButtonStyleButton。
              style: FilledButton.styleFrom(
                minimumSize: const Size(40, 40),
                maximumSize: const Size(40, 40),
                padding: EdgeInsets.zero,
                shape: const CircleBorder(),
              ),
              onPressed: showPause
                  ? () => _controller?.stopGeneration()
                  : (hasText && !_sendInFlight ? () => _send() : null),
              onLongPress:
                  hasText && !_sendInFlight ? () => _send(steer: true) : null,
              child: showPause
                  ? const Icon(Icons.pause_rounded,
                      size: 24, semanticLabel: '停止生成')
                  : const Icon(Icons.arrow_upward_rounded, size: 24),
            ),
          );
        },
      );

  /// 输入区右侧的「左右滑动切换 tab」淡色提示（只叠加，不占布局宽度）。
  ///
  /// 用 [Positioned] 叠在 [TextField] 上而非在输入行 [Row] 里新增子项：后者会
  /// 占宽度把输入框挤窄。整棵子树包 [IgnorePointer]，点按 / 长按选字 / 横滑
  /// 手势全部穿透回输入框与 [_AiComposerSwipe]。
  ///
  /// 显示条件：调用方只在取到导航桥（横滑真的可用）时调用；输入框有字时由
  /// [ValueListenableBuilder] 自行隐藏，把位置让回正文。
  Widget _buildComposerSwipeHint() => Positioned.fill(
        child: IgnorePointer(
          child: ValueListenableBuilder<TextEditingValue>(
            valueListenable: _inputController,
            builder: (context, value, _) {
              if (value.text.isNotEmpty) return const SizedBox.shrink();
              return Align(
                alignment: AlignmentDirectional.centerEnd,
                child: Padding(
                  // 距输入区右缘 8：提示右缘到发送按钮左缘留白 4–8px，不贴按钮。
                  padding: const EdgeInsetsDirectional.only(end: 8),
                  // 窄屏 / 大字号下整体缩小，不横向裁切文字。
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '左右滑动切换 tab'.tl,
                      key: const ValueKey('ai-composer-swipe-hint'),
                      maxLines: 1,
                      softWrap: false,
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant
                                .withValues(alpha: 0.6),
                          ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      );

  // ---------------------------------------------------------------------------
  // 113 号计划：展开输入面板
  // ---------------------------------------------------------------------------

  /// 展开 / 收起唯一的编辑器布局切换。
  ///
  /// 两种布局共用同一个 `TextField` Element（D1）：普通态在操作行 [Row] 的
  /// `Expanded` 里，展开态在面板中部的 `Expanded` 大编辑区里。切换只改布局，
  /// 不复制文本、不清选区、不动 composing；`_composerFieldHostKey` 的
  /// `KeyedSubtree` 负责把 Element 搬到新宿主下。
  Widget _buildComposerTextField({
    required bool expanded,
    required bool compactComposer,
  }) {
    return KeyedSubtree(
      key: _composerFieldHostKey,
      child: TextField(
        key: const ValueKey('ai-message-input'),
        controller: _inputController,
        // v8 预览：无边框、无填充，只保留外壳描边；上下内边距与
        // _composerInputMaxHeight 的预留一致。左内边距为 0（光标贴图标）。
        //
        // 113 第 2 轮：普通态右侧留 36，避开叠在输入框右上角的 28 宽展开
        // 按钮（右距 2 + 按钮 28 + 间隙 6）；展开态没有该按钮，仍只留 12，
        // 由面板外层 16 留白负责左右视觉对称。
        decoration: InputDecoration(
          hintText: '输入消息...'.tl,
          border: InputBorder.none,
          contentPadding: EdgeInsets.only(
            left: 0,
            right: expanded
                ? _kComposerInputRightPaddingExpanded
                : _kComposerInputRightPaddingNormal,
            top: _kComposerInputVerticalPadding,
            bottom: _kComposerInputVerticalPadding,
          ),
          isDense: true,
        ),
        // 030 计划：AI 输入框支持多行折行输入。回车显式绑定为换行，发送只走
        // 右侧发送按钮与长按立即引导两条路径；`_send()` 只读 controller 文本。
        keyboardType: TextInputType.multiline,
        // D2：展开态铺满面板中部的大编辑区，超出部分由输入框自己滚动；
        // expands 要求 maxLines/minLines 同时为 null。
        expands: expanded,
        maxLines: expanded ? null : (compactComposer ? 3 : 6),
        minLines: expanded ? null : 1,
        textAlignVertical: expanded ? TextAlignVertical.top : null,
        textInputAction: TextInputAction.newline,
        onChanged: (_) {
          _composerDraftRevision++;
          _saveDraft();
        },
      ),
    );
  }

  /// 普通输入区 / 展开占位二选一。
  ///
  /// 展开态这里只返回**普通态等高**的空白占位（D1/D4）。占位包含外壳与上下
  /// 留白在内的整个输入区高度，从而保证消息区 `Expanded` 的视口一像素不变；
  /// 面板是覆盖层，不是压缩消息区。
  Widget _buildComposerArea(
    BuildContext context, {
    required EdgeInsets outerPadding,
    required double inputMaxHeight,
    required bool compactComposer,
    required AiMainNavBridge? navBridge,
    required double bodyMaxHeight,
  }) {
    if (_composerExpanded) {
      final frozenHeight = _composerCollapsedHeight ??
          _composerCollapsedFallbackHeight(context);
      return _AiComposerSwipe(
        key: const ValueKey('ai-composer-swipe'),
        enabled: false,
        onSwitchDelta: (delta) => navBridge?.selectRelativeTab(delta),
        child: SizedBox(height: frozenHeight),
      );
    }
    return _AiComposerSwipe(
      key: const ValueKey('ai-composer-swipe'),
      // D6：展开态禁用横滑换 Tab；收起动画期间 `_composerExpanded` 仍为 true，
      // 同样不会换页。
      enabled: navBridge != null && !_composerExpanded,
      onSwitchDelta: (delta) => navBridge?.selectRelativeTab(delta),
      // v8 预览外壳：surfaceContainer 底 + outlineVariant 描边 + 圆角 18，
      // 外层上下各留 6 / 14（preview.dart:642-649）。
      child: Padding(
        padding: outerPadding,
        child: DecoratedBox(
          decoration: _composerShellDecoration(context),
          child: _buildComposerShellContent(
            context,
            expanded: false,
            compactComposer: compactComposer,
            inputMaxHeight: inputMaxHeight,
            navBridge: navBridge,
            bodyMaxHeight: bodyMaxHeight,
          ),
        ),
      ),
    );
  }

  BoxDecoration _composerShellDecoration(BuildContext context) => BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainer,
        border: Border.all(
          color: Theme.of(context).colorScheme.outlineVariant,
        ),
        borderRadius: BorderRadius.circular(18),
      );

  /// 外壳内部：待发标签行 + 待发附件行 + 操作行。
  ///
  /// 普通输入区与展开面板底部操作栏共用同一套结构（D2「不要漏」）：
  /// `#` 提示词、选图、发送/停止、队列状态都还在；唯一差别是展开态的操作行里
  /// 没有编辑器（编辑器在面板中部的大编辑区里，D1）。
  ///
  /// 2026-12-14 第 2 轮：展开态不再把本内容包进 `_composerShellDecoration`
  /// 的胶囊外壳（底部只留操作行、直接铺在面板 surface 上）；普通态仍由
  /// [_buildComposerArea] 包外壳。
  Widget _buildComposerShellContent(
    BuildContext context, {
    required bool expanded,
    required bool compactComposer,
    required double inputMaxHeight,
    required AiMainNavBridge? navBridge,
    required double bodyMaxHeight,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        // D10：待发标签行在两种布局下都包在这个锚点里，提示词面板靠它
        // 计算弹出位置（`_showPromptPanel` 读 `_pendingTagRowKey`）。
        KeyedSubtree(
          key: _pendingTagRowKey,
          child: ConstrainedBox(
            key: const ValueKey('ai-composer-tags'),
            constraints:
                BoxConstraints(maxHeight: math.max(48, bodyMaxHeight * .18)),
            child: SingleChildScrollView(
              primary: false,
              child: _buildPendingTagRow(context),
            ),
          ),
        ),
        // 15轮03号计划：待发附件缩略图行。
        _buildPendingAttachmentRow(context),
        _buildComposerActionRow(
          context,
          expanded: expanded,
          compactComposer: compactComposer,
          inputMaxHeight: inputMaxHeight,
          navBridge: navBridge,
        ),
      ],
    );
  }

  /// 操作行：`#`、选图、编辑器（仅普通态）、发送/停止。
  ///
  /// 113 第 2 轮：发送按钮右侧的 28 宽展开入口已撤销，改为输入框内右上角
  /// 的叠层按钮（见 [_buildComposerExpandButton]）；操作行右侧只剩发送按钮。
  Widget _buildComposerActionRow(
    BuildContext context, {
    required bool expanded,
    required bool compactComposer,
    required double inputMaxHeight,
    required AiMainNavBridge? navBridge,
  }) {
    final loading = _controller!.isLoading;
    return Padding(
      // v8 预览：行内 4/4/8/4 内边距。2026-12-14 用户四次反馈后的几何：
      // `#` 点击区宽 30（左缘外壳 +4）、选图图标位于外壳 +34（点击区 28 宽），
      // 故 TextField 左缘 = 外壳 +62，光标即落在 +62。五次反馈后再把 `#` 图标
      // 在 30 宽点击区内右移 6（图标外壳 +4 → +10），两图标间距 10 → 4；
      // 点击区与选图/光标位置不变。两图标按钮各加 bottom:4，使其 40 高点击区
      // 的视觉中心与 48 高发送按钮的圆心同高。
      padding: const EdgeInsets.fromLTRB(4, 4, 8, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          // 加载中隐藏两个入口时用占位保持 Row 的子节点数量与类型稳定：
          // 否则 Expanded 会因换位被重建，其内部 AnimatedSize 的 State 丢失，
          // 输入区高度过渡（800ms）不会播放。
          if (!loading)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: CompositedTransformTarget(
                link: _promptPanelLink,
                child: IconButton(
                  key: _promptTagButtonKey,
                  onPressed:
                      _controller!.isLoading || _controller!.pendingDownload != null
                          ? null
                          : _togglePromptPanel,
                  tooltip: '提示词标签',
                  // 图标 20（v8 预览），点击区固定 30×40。
                  visualDensity: VisualDensity.standard,
                  iconSize: 20,
                  // 2026-12-14 用户三次反馈后曾把 `#` 图标贴点击区左缘
                  // （外壳左缘 +4）；五次反馈要求「太贴外壳左缘，往右挪一点」，
                  // 改为在 30 宽点击区内左内边距 6，图标落在外壳 +10
                  // （点击区左右缘 4/34 与选图左缘 34、光标 +62 均不变）。
                  padding: const EdgeInsetsDirectional.only(start: 6),
                  // 2026-12-14 用户第四次反馈：选图图标与光标整体左移 10px，
                  // 点击区宽 40 → 30（图标仍贴左缘 = 外壳 +4），使 `#` 与选图
                  // 两图标间距从 20 收到 10、TextField 左缘从 +72 收到 +62。
                  constraints:
                      const BoxConstraints(minWidth: 30, minHeight: 40),
                  alignment: AlignmentDirectional.centerStart,
                  // 30×40 为 2026-12-14 用户四次反馈后的点击区尺寸；shrinkWrap
                  // 避免 M3 默认把点击区外扩，破坏与预览一致的宽度。
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: Icon(
                    Icons.tag,
                    color: _promptPanelEntry != null
                        ? Theme.of(context).colorScheme.primary
                        : null,
                  ),
                ),
              ),
            )
          else
            const SizedBox.shrink(),
          // 15轮03号计划：选图按钮（图标贴左）。
          // 2026-12-14 用户四次反馈：`#` 点击区收到 30 后，本按钮左缘/图标
          // 随之前移到外壳 +34；按钮自身仍 28 宽，让 TextField 左移，光标
          // 贴近图标右缘（外壳 +62，图标右缘 +54，间距 8）。
          if (!loading)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: IconButton(
                onPressed: _controller!.isLoading ||
                        _controller!.pendingDownload != null ||
                        _sendInFlight
                    ? null
                    : _pickAttachments,
                tooltip: '发送图片'.tl,
                visualDensity: VisualDensity.standard,
                iconSize: 20,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 40),
                alignment: AlignmentDirectional.centerStart,
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: Icon(
                  Icons.image_outlined,
                  color: _pendingAttachments.isNotEmpty
                      ? Theme.of(context).colorScheme.primary
                      : null,
                ),
              ),
            )
          else
            const SizedBox.shrink(),
          Expanded(
            child: expanded
                // 展开态操作行里没有编辑器：它已经挂在面板中部的大编辑区里。
                ? const SizedBox.shrink()
                : _buildComposerEditor(
                    context,
                    inputMaxHeight: inputMaxHeight,
                    compactComposer: compactComposer,
                    navBridge: navBridge,
                  ),
          ),
          _buildSendButton(),
        ],
      ),
    );
  }

  /// 普通态编辑器：自动变高 + 800ms 过渡 + 右侧横滑提示 + 右上角展开按钮。
  Widget _buildComposerEditor(
    BuildContext context, {
    required double inputMaxHeight,
    required bool compactComposer,
    required AiMainNavBridge? navBridge,
  }) {
    return _ComposerResizeFollow(
      // D4：展开 / 收起动画期间不回调（见 _onComposerHeightChanged）。
      onHeightChanged: _onComposerHeightChanged,
      child: ConstrainedBox(
        // 普通模式最多约 5.5 行（第 6 行只露半行，再多由 TextField 内部滚动）；
        // 键盘紧凑模式回到 3 行。
        constraints: BoxConstraints(maxHeight: inputMaxHeight),
        child: AnimatedSize(
          key: const ValueKey('ai-composer-autoheight'),
          // 800ms 为用户指定值，变高/变矮同用。
          duration: _kComposerResizeDuration,
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          // 用户真机反馈：hint「输入消息...」与右侧发送按钮之间看不出这里能
          // 横滑换 Tab，补一行淡色提示。用 Stack + Positioned 叠在输入区右侧，
          // 而不是在 Row 里新增子项——后者会占宽度、把输入框挤窄；TextField 仍
          // 是 Stack 里唯一的尺寸来源，AnimatedSize 量到的高度不变。
          //
          // 113 第 2 轮：展开入口同样改成叠层（输入框右上角），因此需要
          // LayoutBuilder 拿到输入区真实可用宽度，才能用 TextPainter 换算视觉
          // 行数（行数阈值 4）。TextField 宽度 = Stack 宽度，文本可用宽度再减
          // contentPadding（左 0 + 右 36）。
          child: LayoutBuilder(
            builder: (context, constraints) => Stack(
              fit: StackFit.passthrough,
              children: [
                _buildComposerTextField(
                  expanded: false,
                  compactComposer: compactComposer,
                ),
                if (navBridge != null) _buildComposerSwipeHint(),
                _buildComposerExpandButton(
                  context,
                  textWidth: constraints.maxWidth -
                      _kComposerInputRightPaddingNormal,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 输入框内右上角的「展开输入」按钮（113 第 2 轮，QQ 式）。
  ///
  /// - 位置：`Positioned(top: 2, right: 2)` 叠在输入框右上角（28×28 圆形浅底），
  ///   不占 Row 宽度、不影响 AnimatedSize 高度；
  /// - 显示条件：文本的**视觉行数 ≥ 4**（含自动换行、末尾换行产生的空行；
  ///   空输入 0 行）。行数由 [TextPainter] 按输入框真实可用宽度即时计算，
  ///   **不读 AnimatedSize 的高度**（那有 800ms 滞后）；
  /// - 与横滑提示：提示只在空输入显示、本按钮只在 ≥4 行显示，二者不会同时
  ///   出现，且空输入时按钮子树不构建，不会抢点按 / 横滑。
  Widget _buildComposerExpandButton(
    BuildContext context, {
    required double textWidth,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _inputController,
      builder: (context, value, _) {
        final lines = _composerVisualLineCount(context, value.text, textWidth);
        final visible = lines >= _kComposerExpandMinLines;
        // 始终返回 Positioned，保证 Stack 的子项数量/类型稳定；隐藏时只留
        // 0×0 的 SizedBox.shrink，不构建按钮、不参与命中。
        return Positioned(
          top: _kComposerExpandButtonInset,
          right: _kComposerExpandButtonInset,
          child: visible
              ? IconButton(
                  key: const ValueKey('ai-composer-expand'),
                  onPressed: _expandComposer,
                  tooltip: '展开输入'.tl,
                  iconSize: 16,
                  padding: EdgeInsets.zero,
                  visualDensity: VisualDensity.standard,
                  constraints: const BoxConstraints.tightFor(
                    width: _kComposerExpandButtonSize,
                    height: _kComposerExpandButtonSize,
                  ),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    backgroundColor: colorScheme.surfaceContainerHighest,
                    foregroundColor: colorScheme.onSurfaceVariant,
                    shape: const CircleBorder(),
                  ),
                  icon: const Icon(Icons.open_in_full),
                )
              : const SizedBox.shrink(),
        );
      },
    );
  }

  /// 按输入框当前可用宽度计算文本的**视觉行数**（113 第 2 轮行数阈值）。
  ///
  /// - 空文本 = 0 行；
  /// - 自动换行按 [TextPainter] 的真实排版分行；
  /// - `'\n'` 产生的空行也计入：`'a\n'` = 2 行、`'\n'` = 2 行（与输入框实际
  ///   可放下的行数一致，TextPainter 的 line metrics 已包含尾随空行）；
  /// - 样式取 `bodyLarge`（TextField 未传 `style` 时的 M3 默认），并带
  ///   `MediaQuery.textScaler`，与输入框实际排版一致；
  /// - 宽度传文本真正可用的宽度：输入框总宽减去 `contentPadding.horizontal`。
  ///   本输入框 `InputBorder.none` 且非填充，InputDecorator 的 `inputGap` 为 0，
  ///   所以文本可用宽度 = 总宽 - (left 0 + right 36)。
  int _composerVisualLineCount(
    BuildContext context,
    String text,
    double textWidth,
  ) {
    if (text.isEmpty) return 0;
    final painter = TextPainter(
      text: TextSpan(text: text, style: Theme.of(context).textTheme.bodyLarge),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: null,
    )..layout(maxWidth: math.max(0, textWidth));
    final lines = painter.computeLineMetrics().length;
    painter.dispose();
    return lines;
  }

  /// 1 行普通输入区的回退高度：仅在展开瞬间量不到真实高度时兜底。
  double _composerCollapsedFallbackHeight(BuildContext context) {
    final style = Theme.of(context).textTheme.bodyLarge;
    final fontSize = style?.fontSize ?? 16;
    final lineHeight = MediaQuery.textScalerOf(context).scale(fontSize) *
        (style?.height ?? 1.4);
    // 1 行编辑区 + 上下内边距 + 操作行 4/4 + 外壳上下留白 6/14。
    return lineHeight + _kComposerInputVerticalPadding * 2 + 8 + 20;
  }

  /// 布局切换前先收掉提示词弹层（D10）。
  ///
  /// 弹层用 `CompositedTransformFollower` 锚在 `_promptTagButtonKey` 上；
  /// 布局一换锚点就失效，必须先关。只收弹层、**不清**已选标签集合——那些是
  /// 用户草稿状态，切换布局必须保留。
  void _closePromptPanelIfOpen() {
    if (_promptPanelEntry != null) _closePromptPanel();
  }

  void _expandComposer() {
    if (!mounted) return;
    if (_composerExpanded) {
      // 收起动画进行中再次点开：从当前位置接续展开，不重置回起点（D7）。
      _composerExpandController.forward();
      return;
    }
    _closePromptPanelIfOpen();
    final areaBox =
        _composerAreaKey.currentContext?.findRenderObject() as RenderBox?;
    final frozenArea =
        (areaBox != null && areaBox.hasSize && areaBox.size.height > 0)
            ? areaBox.size.height
            : null;
    final queueBox =
        _composerQueueKey.currentContext?.findRenderObject() as RenderBox?;
    final frozenQueue =
        (queueBox != null && queueBox.hasSize) ? queueBox.size.height : 0.0;
    setState(() {
      _composerCollapsedHeight = frozenArea;
      _composerFrozenQueueHeight = frozenQueue;
      _composerExpanded = true;
    });
    _composerExpandController.forward(from: 0);
  }

  void _collapseComposer() {
    if (!mounted || !_composerExpanded) return;
    _closePromptPanelIfOpen();
    // 只反向播动画；面板层与 `_composerExpanded` 在 dismissed 回调里一起撤，
    // 保证 800ms 内 canPop 仍为 false、重复返回不会退页（D7）。
    _composerExpandController.reverse();
  }

  void _onComposerExpandStatusChanged(AnimationStatus status) {
    if (status != AnimationStatus.dismissed) return;
    if (!_composerExpanded) return;
    if (!mounted) {
      _composerExpanded = false;
      _composerCollapsedHeight = null;
      _composerFrozenQueueHeight = null;
      return;
    }
    setState(() {
      _composerExpanded = false;
      _composerCollapsedHeight = null;
      _composerFrozenQueueHeight = null;
    });
  }

  /// 只清展开状态字段：不 setState、不碰动画控制器。
  ///
  /// deactivate / dispose 阶段（可能正处于构建或已失活）只能走这条路径。
  void _clearComposerExpansionState() {
    _composerExpanded = false;
    _composerCollapsedHeight = null;
    _composerFrozenQueueHeight = null;
  }

  /// D8：切会话 / 新建会话时强制回普通态（展开状态不持久化）。
  void _resetComposerExpansion({bool notify = false}) {
    _composerExpandController.stop();
    final changed = _composerExpanded ||
        _composerCollapsedHeight != null ||
        _composerFrozenQueueHeight != null;
    _clearComposerExpansionState();
    if (notify && changed && mounted) setState(() {});
  }

  /// 展开面板层（D2/D3/D7）。
  ///
  /// 面板内容按 body 全高布局一次，再靠外层 `Padding.top` 把**可见区域**从
  /// 「普通输入区高度」连续放大到 body 全高：内容底部始终贴着 body 底部，
  /// 所以底部操作栏在整段过渡里都停在原位，只有编辑区在向上展开（等价于
  /// 连续的尺寸+位置过渡，且不会逐帧重排编辑区内容）。
  ///
  /// 高度直接取 [bodyHeight]（= `bodyConstraints.maxHeight`，AppBar 之下、
  /// 键盘之上），**不再减 `viewInsets.bottom`**：Scaffold 已经避让过键盘（D3）。
  Widget _buildComposerPanelLayer(
    BuildContext context, {
    required double bodyHeight,
    required EdgeInsets outerPadding,
    required double queuedMaxHeight,
  }) {
    final content = _buildExpandedComposerContent(
      context,
      bodyHeight: bodyHeight,
      outerPadding: outerPadding,
      queuedMaxHeight: queuedMaxHeight,
    );
    final startHeight = math.min(
      _composerCollapsedHeight ?? _composerCollapsedFallbackHeight(context),
      bodyHeight,
    );
    return AnimatedBuilder(
      animation: _composerExpandCurve,
      child: content,
      builder: (context, child) {
        final progress = _composerExpandCurve.value.clamp(0.0, 1.0);
        final visibleHeight = startHeight + (bodyHeight - startHeight) * progress;
        return Padding(
          padding: EdgeInsets.only(top: bodyHeight - visibleHeight),
          child: ClipRect(
            key: const ValueKey('ai-expanded-composer'),
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: bodyHeight,
                  child: child!,
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 展开面板内容（按 body 全高布局）。
  Widget _buildExpandedComposerContent(
    BuildContext context, {
    required double bodyHeight,
    required EdgeInsets outerPadding,
    required double queuedMaxHeight,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    return GestureDetector(
      // 面板是覆盖层：整块必须吃掉指针，不能让点击穿透回下面的消息列表
      // （结果卡有 onTap，穿透会误跳详情页）。
      behavior: HitTestBehavior.opaque,
      child: Material(
        color: colorScheme.surface,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(_kComposerPanelRadius),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: [
            _buildExpandedComposerTopBar(context),
            // 113 号计划 M1：面板是不透明覆盖层，消息区的错误横幅被完全遮住，
            // 所以面板内顶栏之下再挂一份（同一实现、同一清除语义）。
            if (_controller!.error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: _buildErrorBanner(context),
              ),
            // D2：中间是唯一的编辑器（同一个 TextField），长文在内部滚动。
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: _buildComposerTextField(
                  expanded: true,
                  compactComposer: false,
                ),
              ),
            ),
            // D2「不要漏」：队列状态行随布局移进面板（展开期间普通区留等高
            // 占位，见 build 里的队列行分支）。
            _buildQueuedMessages(
              context,
              queuedMaxHeight,
              controller: _expandedQueuedScrollController,
            ),
            // 底部操作区（113 第 2 轮）：直接铺在面板 surface 上，**不再**套
            // 普通输入区的胶囊外壳（无 DecoratedBox / 圆角 / 边框）；只保留
            // 待发标签行 + 待发附件行 + 操作行（`#`、选图、发送/停止），左右
            // 12 / 底 14 与普通态外缘留白一致，操作行图标因此仍与编辑区左缘
            // （面板 +16）对齐。收起入口统一在右上角圆形向下箭头，这里不再
            // 重复放收起按钮。
            Padding(
              padding: outerPadding,
              child: _buildComposerShellContent(
                context,
                expanded: true,
                compactComposer: false,
                inputMaxHeight: 0,
                navBridge: null,
                bodyMaxHeight: bodyHeight,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 生成错误横幅（113 号计划 M1）。
  ///
  /// 两处渲染同一份实现：普通态挂在消息区底部，展开态挂在面板顶栏之下。
  /// 面板是覆盖整个 body 的不透明 `Material`，消息区里的横幅会被整块遮住，
  /// 不补一份就会出现「展开态失败却没有任何提示」。样式与 `_controller!.error`
  /// 的单一真源保持一致，避免两处日后各自漂移。
  Widget _buildErrorBanner(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(8),
      color: colorScheme.errorContainer,
      child: Text(
        _controller!.error ?? '',
        style: TextStyle(color: colorScheme.onErrorContainer, fontSize: 12),
      ),
    );
  }

  /// 展开面板顶部一行：右上角收起按钮。
  ///
  /// 113 第 2 轮（2026-12-14 用户真机反馈）：改成 QQ 式**圆形浅底 + 向下
  /// 箭头**（`surfaceContainerHighest` 底、`Icons.keyboard_arrow_down`，
  /// 32×32 点击区，tooltip「收起输入」）；原 `Icons.close_fullscreen` 双向
  /// 箭头不再使用。顶栏仍保留 48 高，让按钮不压住编辑区正文与错误横幅。
  Widget _buildExpandedComposerTopBar(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: 48,
      child: Row(
        children: [
          const SizedBox(width: 12),
          const Spacer(),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: IconButton(
              key: const ValueKey('ai-composer-panel-close'),
              onPressed: _collapseComposer,
              tooltip: '收起输入'.tl,
              iconSize: 20,
              padding: EdgeInsets.zero,
              visualDensity: VisualDensity.standard,
              constraints: const BoxConstraints.tightFor(
                width: _kComposerPanelCloseButtonSize,
                height: _kComposerPanelCloseButtonSize,
              ),
              style: IconButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                backgroundColor: colorScheme.surfaceContainerHighest,
                foregroundColor: colorScheme.onSurfaceVariant,
                shape: const CircleBorder(),
              ),
              icon: const Icon(Icons.keyboard_arrow_down),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildQueuedMessages(
    BuildContext context,
    double maxHeight, {
    ScrollController? controller,
  }) {
    final scrollController = controller ?? _queuedScrollController;
    final queued = _controller!.queuedMessages;
    _expandedQueuedIds.retainAll(queued.map((m) => m.pendingId).toSet());
    if (queued.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: ConstrainedBox(
        key: const ValueKey('ai-queued-status'),
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Scrollbar(
          controller: scrollController,
          child: ListView.builder(
            key: const ValueKey('ai-queued-list'),
            controller: scrollController,
            primary: false,
            shrinkWrap: true,
            padding: EdgeInsets.zero,
            itemCount: queued.length,
            itemBuilder: (context, index) {
              final item = queued[index];
              final expanded = _expandedQueuedIds.contains(item.pendingId);
              return Column(
                key: ValueKey('ai-queued-row-${item.pendingId}'),
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(children: [
                    Expanded(
                      child: Semantics(
                        label:
                            '${item.isSteer ? '当前动作结束后优先发送' : '当前轮结束后发送'}：${item.text}',
                        child: InkWell(
                          onTap: () => setState(() {
                            if (expanded) {
                              _expandedQueuedIds.remove(item.pendingId);
                            } else {
                              _expandedQueuedIds.add(item.pendingId);
                            }
                          }),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Text(item.text,
                                maxLines: 1, overflow: TextOverflow.ellipsis),
                          ),
                        ),
                      ),
                    ),
                    SizedBox.square(
                      dimension: 48,
                      child: IconButton(
                        key: ValueKey('ai-queued-steer-${item.pendingId}'),
                        tooltip: item.isSteer ? '已提升为立即引导' : '立即引导这条消息',
                        onPressed: item.isSteer
                            ? null
                            : () =>
                                _controller?.steerQueuedMessage(item.pendingId),
                        icon: const Icon(Icons.arrow_upward),
                      ),
                    ),
                  ]),
                  if (expanded)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: SelectableText(item.text),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  /// 40 号计划 §6.5.7：AI 下载清单入口的可见性。
  ///
  /// - 开关开启：保持既有「始终显示（含空队列）」行为；
  /// - 开关关闭：队列里没有任何可见来源条目时没有可展示内容，入口一起隐藏。
  /// 隐藏只影响入口，不删除队列数据。结果列表页 AppBar 的「下载队列」用同一条件。
  Widget _buildDownloadQueueButton() => Positioned(
        right: 12,
        bottom: 8,
        child: SizedBox.square(
          dimension: 48,
          child: ListenableBuilder(
            listenable: AiDownloadQueue.instance,
            builder: (context, _) {
              final config = ComicSourceSettings.fromSettings(appdata.settings);
              final visibleCount = AiDownloadQueue.instance.items
                  .where((item) => config.isSourceListed(item.source))
                  .length;
              if (!config.r18SourcesVisible && visibleCount == 0) {
                return const SizedBox.shrink();
              }
              return Badge(
                label: visibleCount > 0 ? Text('$visibleCount') : null,
                isLabelVisible: visibleCount > 0,
                child: FloatingActionButton.small(
                  key: const ValueKey('ai-download-queue'),
                  heroTag: 'ai_download_queue_fab',
                  elevation: 2,
                  onPressed: () => Navigator.of(context).push(
                    AppPageRoute(builder: (_) => const AiDownloadListPage()),
                  ),
                  tooltip: 'AI 下载清单',
                  child: const Icon(Icons.download_outlined, size: 18),
                ),
              );
            },
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (_controller == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final navBridge = StateController.findOrNull<AiMainNavBridge>();
    final compactTabs = navBridge?.compactTabs;
    // 112 号计划：折叠开关（设置 192）在 build 时现读。从设置页返回本页会重跑
    // build，检测到翻转就重排滚动锚点——折叠改变 display item 数量与 index 语义。
    final foldEnabled = isAiToolRunFoldEnabled;
    if (_lastFoldEnabledInBuild != null &&
        _lastFoldEnabledInBuild != foldEnabled) {
      _handleFoldSettingChanged();
    }
    _lastFoldEnabledInBuild = foldEnabled;
    final displayItems = _buildDisplayItems(
      _controller!.displayMessages,
      foldEnabled: foldEnabled,
      streamingMessage: _controller!.streamingMessage,
    );
    final compactComposer = MediaQuery.sizeOf(context).height -
            MediaQuery.viewInsetsOf(context).bottom <
        500;
    // 15号计划：把渲染快照与真实 itemCount 暂存到字段，供 pending 落位、
    // 位置保存（末项可见判定）以及后续索引面板复用。
    _displayItems = displayItems;
    final listItemCount =
        displayItems.length + (_controller!.pendingDownload != null ? 1 : 0);
    _listItemCount = listItemCount;
    return PopScope(
      // 15号计划：索引面板打开时也先拦返回键关面板，与提示词面板一致。
      // 113 号计划（D6/D7）：展开输入面板同样先收面板；收起动画结束前
      // `_composerExpanded` 仍为 true，所以重复返回不会把页面退掉。
      canPop: _promptPanelEntry == null &&
          !_indexPanelVisible &&
          !_composerExpanded,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        // 111 号计划：侧栏打开时返回只关侧栏（通常已由登记在路由上的
        // LocalHistoryEntry 先接住，这里只是兜底）。
        // 113 号计划（D6）返回优先级：侧栏 → 提示词弹层 → 展开面板 →
        // 索引面板 → 原页面。
        if (_drawerHistoryEntry != null) {
          _closeDrawer();
        } else if (_promptPanelEntry != null) {
          _closePromptPanel();
        } else if (_composerExpanded) {
          _collapseComposer();
        } else {
          _closeIndexPanel();
        }
      },
      child: Scaffold(
        key: _scaffoldKey,
        appBar: AppBar(
          automaticallyImplyLeading: false,
          titleSpacing: 0,
          leading: IconButton(
            focusNode: _drawerButtonFocus,
            tooltip: '打开侧栏',
            icon: const Icon(Icons.menu),
            onPressed: _openDrawer,
          ),
          title: Row(
            children: [
              const SizedBox(width: 4),
              // 窄屏防溢出：小 Tab 必须拿到有限 maxWidth，用 Expanded 吃掉剩余
              // 宽度后交给内部 LayoutBuilder 按实际可用宽度收缩；不能再当 Row 的
              // 非 flex 子项（那样 maxWidth 是 ∞，slot 恒为 clamp 上限）。
              if (compactTabs != null && compactTabs.tabs.isNotEmpty)
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: _AiCompactTabs(
                      tabs: compactTabs.tabs,
                      activeIndex: compactTabs.activeIndex,
                      onTap: compactTabs.onTap,
                    ),
                  ),
                ),
              // 无桥（独立预览 / 只挂 AiChatPage 的测试）时不渲染 Hub 三入口，
              // 与导航桥「取不到桥必须优雅降级」的契约一致。
              if (navBridge != null) ...[
                SizedBox(width: 44, height: 48, child: IconButton(tooltip: '在线搜索', icon: const Icon(Icons.travel_explore), onPressed: navBridge.onOnlineSearch)),
                SizedBox(width: 44, height: 48, child: IconButton(tooltip: '搜索', icon: const Icon(Icons.search), onPressed: navBridge.onSearch)),
                SizedBox(width: 44, height: 48, child: IconButton(tooltip: '设置', icon: const Icon(Icons.settings), onPressed: navBridge.onSettings)),
              ],
              IconButton(
                icon: const Icon(Icons.delete_outline),
                tooltip: '清空对话'.tl,
                onPressed: _controller!.isLoading
                    ? null
                    : () {
                        if (_controller!.isDisposed) return;
                        _invalidateConversationLoad();
                        _saveScrollOffset();
                        _controller!.clear();
                        setState(_scrollToBottomAfterFrame);
                      },
              ),
            ],
          ),
        ),
        body: LayoutBuilder(builder: (context, bodyConstraints) {
          // v8 输入区：普通模式最高约 5.5 行（5 整行 + 第 6 行露半行）；键盘
          // 紧凑模式 3 行；body 可用高度极小时再收到 1 行（横屏 + 键盘 +
          // 大字号的极端组合，避免输入区把消息区/队列行挤成溢出）。
          final tinyComposerBody =
              bodyConstraints.maxHeight < _kComposerTinyBodyHeight;
          final composerInputMaxHeight = _composerInputMaxHeight(
            context,
            compactComposer,
            bodyHeight: bodyConstraints.maxHeight,
          );
          // 同一极端组合下，外壳上下留白也一并收掉（正常屏幕上仍是 v8 的 6/14）。
          // 2026-12-14 用户二次反馈：输入区左右不要贴屏幕边，各留 12px。
          final composerOuterPadding = tinyComposerBody
              ? EdgeInsets.zero
              : const EdgeInsets.only(left: 12, right: 12, top: 6, bottom: 14);
          // 111 号计划 v8：抽屉宽 min(312, 0.86×宽)；跟手位移、遮罩透明度与
          // 焦点排除都由 _drawerController.value 驱动（见 _swipeToOpen /
          // _drawerDragArea），不再交给 Scaffold.drawer 的固定动画。
          final drawerWidth = math.min(312.0, bodyConstraints.maxWidth * 0.86);
          final scrimColor = Theme.of(context).colorScheme.scrim;
          return Stack(
            children: [
              AnimatedBuilder(
                animation: _drawerController,
                builder: (context, child) => ExcludeFocus(
                  excluding: _drawerController.value == 1,
                  child: child!,
                ),
                child: Column(
                children: [
                  // 消息列表
                  Expanded(
                    // 111 号计划 v8：只有消息区参与右滑开栏，顶栏/输入区不参与。
                    child: _swipeToOpen(
                      drawerWidth,
                      _controller!.displayMessages.isEmpty &&
                              _controller!.pendingDownload == null
                        ? Stack(children: [
                            _buildEmptyGuide(context),
                            _buildDownloadQueueButton(),
                          ])
                        // Fix B（13号计划）：pending 期间用 Opacity=0 遮住列表，
                        // 消除切 tab/切会话时的首帧闪烁。IgnorePointer 同步屏蔽
                        // 触摸命中，防止不可见时意外触发手势。
                        : IgnorePointer(
                            ignoring: _hasPendingScroll,
                            child: Opacity(
                              opacity: _hasPendingScroll ? 0.0 : 1.0,
                              child: Stack(
                                children: [
                                  GestureDetector(
                                    behavior: HitTestBehavior.translucent,
                                    onTap: () =>
                                        FocusScope.of(context).unfocus(),
                                    // 15号计划：换成按 index 定位的列表，
                                    // 为"恢复阅读位置 / 索引面板跳转"提供原生能力。
                                    // scrollController 仍传 _scrollController（fork 必填），
                                    // 贴底判定与自动跟随继续走像素路径。
                                    child: NotificationListener<
                                            ScrollNotification>(
                                        onNotification: _onMessageScroll,
                                        child: PageStorage(
                                            bucket: _messagePageStorage,
                                            child: ScrollablePositionedList
                                                .builder(
                                              key: ValueKey(
                                                  'ai-message-list-${_controller!.conversationId ?? ''}'),
                                              scrollController:
                                                  _scrollController,
                                              itemScrollController:
                                                  _itemScrollController,
                                              itemPositionsListener:
                                                  _itemPositionsListener,
                                              initialScrollIndex:
                                                  _initialScrollIndex,
                                              // 111 号计划 v8（M3）：顶部为浮动标题胶囊
                                              // （Positioned.fill(top: 6) + 高 28 起，覆盖
                                              // y=6~34）留出固定避让区：top 46 来自 v8 预览；
                                              // bottom 52 是 2026-12-14 用户真机反馈（正文
                                              // 底部与输入框留出约两个悬浮按钮总高一半的
                                              // 间距），预览的 bottom 4 已不适用。左右保留
                                              // 原 8 以免改变消息横向排版。固定值，不随标题
                                              // 显隐变化，保持锚点语义。
                                              padding: const EdgeInsets.only(
                                                left: 8,
                                                right: 8,
                                                top: 46,
                                                bottom: 52,
                                              ),
                                              itemCount: listItemCount,
                                              itemBuilder: (context, index) {
                                                // 15号计划：itemBuilder 读快照字段而不是 build
                                                // 局部变量——ScrollablePositionedList 会在过渡帧
                                                // 用上一帧的 delegate 构建，读闭包捕获的旧 list
                                                // 可能越界。
                                                assert(() {
                                                  widget
                                                      .onMessageItemBuiltForTesting
                                                      ?.call(index);
                                                  return true;
                                                }());
                                                final items = _displayItems;
                                                // 如果是最后一项且有 pendingDownload，显示确认卡片
                                                if (index >= items.length) {
                                                  final pending = _controller!
                                                      .pendingDownload;
                                                  if (pending == null) {
                                                    return const SizedBox
                                                        .shrink();
                                                  }
                                                  // 111 号计划：下载确认卡有
                                                  // 自己的操作区，起手不参与右滑
                                                  // 开栏（v8 对新外壳不接管卡片）。
                                                  return _KeepContentDrag(
                                                    child: _DownloadConfirmCard(
                                                      pending: pending,
                                                      onConfirm: (confirmed) =>
                                                          _controller!
                                                              .confirmDownload(
                                                                  confirmed),
                                                    ),
                                                  );
                                                }
                                                final item = items[index];
                                                if (item is _SingleItem) {
                                                  return _MessageBubble(
                                                    message: item.message,
                                                    streaming: identical(
                                                        item.message,
                                                        _controller!
                                                            .streamingMessage),
                                                  );
                                                } else if (item is _ToolRun) {
                                                  // 112 号计划：折叠行 State 按
                                                  // 首条消息实例挂 key，列表重排
                                                  // （流式 itemCount 变化）时展开
                                                  // 态不会串到别的 run 上。
                                                  return _ToolRunCard(
                                                    key: ValueKey(
                                                        'ai-tool-run-${item.messages.first.hashCode}-${item.stepCount}'),
                                                    run: item,
                                                  );
                                                } else if (item is _ToolGroup) {
                                                  return _ToolGroupCard(
                                                      group: item);
                                                }
                                                return const SizedBox.shrink();
                                              },
                                            ))),
                                  ),
                                  // 15号计划：右边缘长按触发条。只放在消息列表区域内，
                                  // 不覆盖输入区与右下 FAB，避免长按发送按钮/FAB 时
                                  // 误开面板。translucent 让命中同时落到下层列表，
                                  // 竖向拖动由列表的 drag 手势在竞技场里胜出，
                                  // 因此不吞滚动；单击也照旧传给收键盘的 onTap。
                                  // 页面右边缘无 endDrawer、无 tab 横滑，
                                  // AppPageRoute 的侧滑返回固定在 left:0 宽 20，
                                  // 与本条无冲突。
                                  // 16号计划：触发条升级——四段手势回调 + 可见胶囊。
                                  // GestureDetector behavior 保持 translucent，
                                  // 视觉胶囊不设手势回调、不拦截命中，
                                  // 竖向拖动仍由下层列表在竞技场里胜出。
                                  // 17号计划修正：命中区从 20dp 扩到 36dp，
                                  // 增加的 16dp 向左（屏幕内侧）延伸，
                                  // 视觉索引条仍贴右边缘，命中区更宽更好打中。
                                  Positioned(
                                    top: 0,
                                    bottom: 0,
                                    right: 0,
                                    width: 36,
                                    child: Semantics(
                                      label: '消息索引，长按打开',
                                      child: Stack(
                                        children: [
                                          // GestureDetector 不暴露 duration 参数；
                                          // 用 RawGestureDetector + 自定义
                                          // LongPressGestureRecognizer 把触发时间
                                          // 从默认 500ms 缩短到 200ms，手感更灵敏。
                                          RawGestureDetector(
                                            behavior:
                                                HitTestBehavior.translucent,
                                            gestures: {
                                              LongPressGestureRecognizer:
                                                  GestureRecognizerFactoryWithHandlers<
                                                      LongPressGestureRecognizer>(
                                                () =>
                                                    LongPressGestureRecognizer(
                                                  duration: const Duration(
                                                    milliseconds: 200,
                                                  ),
                                                  debugOwner: this,
                                                ),
                                                (LongPressGestureRecognizer
                                                    instance) {
                                                  instance.onLongPressStart =
                                                      (d) {
                                                    _longPressStartGlobal =
                                                        d.globalPosition;
                                                    // 17号计划步骤 3：起点与"当前位置"
                                                    // 各存一份，前者只喂面板定位。
                                                    _dragCurrentGlobal =
                                                        d.globalPosition;
                                                    _openIndexPanel();
                                                    // 刚按下未移动时不设 _dragHoverIndex，
                                                    // 避免打开面板瞬间产生不必要的拖选高亮。
                                                    // 第一次 MoveUpdate 才开始高亮跟踪；
                                                    // 若原地松手，End 里当场算坐标。
                                                  };
                                                  instance.onLongPressMoveUpdate =
                                                      (d) {
                                                    _dragCurrentGlobal =
                                                        d.globalPosition;
                                                    // 用缓存，不重复 build。
                                                    final hover =
                                                        _indexFromGlobalY(
                                                      d.globalPosition.dy,
                                                      _cachedIndexEntries,
                                                    );
                                                    if (hover !=
                                                        _dragHoverIndex) {
                                                      setState(
                                                        () => _dragHoverIndex =
                                                            hover,
                                                      );
                                                    }
                                                    // 17号计划步骤 7：边缘自动滚动只在这里
                                                    // 启动/改速。手指停住后不再有回调，
                                                    // 靠 Ticker 自持续（详见 _onEdgeScrollTick）。
                                                    _updateEdgeAutoScroll();
                                                  };
                                                  instance.onLongPressEnd =
                                                      (d) {
                                                    // 松手先停自动滚动，再读 hover：
                                                    // 保证跳转目标就是松手瞬间那一行，
                                                    // 不会被后续 tick 又改掉。
                                                    _stopEdgeAutoScroll();
                                                    final entries =
                                                        _cachedIndexEntries;
                                                    // 若有移动轨迹则用缓存的 hover index；
                                                    // 若原地松手（_dragHoverIndex==null）则
                                                    // 当场用松手坐标换算，保证一律跳转。
                                                    final idx =
                                                        _dragHoverIndex ??
                                                            _indexFromGlobalY(
                                                              d.globalPosition
                                                                  .dy,
                                                              entries,
                                                            );
                                                    setState(() {
                                                      _dragHoverIndex = null;
                                                      _longPressStartGlobal =
                                                          null;
                                                      _dragCurrentGlobal = null;
                                                    });
                                                    if (entries.isEmpty) {
                                                      _closeIndexPanel();
                                                      return;
                                                    }
                                                    final target =
                                                        entries.firstWhere(
                                                      (e) =>
                                                          e.index ==
                                                          (idx ??
                                                              entries
                                                                  .first.index),
                                                      orElse: () =>
                                                          entries.first,
                                                    );
                                                    // _jumpToIndexEntry 内含 _closeIndexPanel。
                                                    _jumpToIndexEntry(target);
                                                  };
                                                  instance.onLongPressCancel =
                                                      () {
                                                    _stopEdgeAutoScroll();
                                                    setState(() {
                                                      _dragHoverIndex = null;
                                                      _longPressStartGlobal =
                                                          null;
                                                      _dragCurrentGlobal = null;
                                                    });
                                                    _closeIndexPanel();
                                                    // 取消不跳转。
                                                  };
                                                },
                                              ),
                                            },
                                          ),
                                          // 17号计划步骤 12：细胶囊 → 迷你索引条。
                                          // 不设手势回调、不拦截命中（IgnorePointer），
                                          // 命中区仍是上面那个 20dp 宽的
                                          // GestureDetector，长按照旧触发面板。
                                          IgnorePointer(
                                            // Create the ticks only once their restored position
                                            // is known, so their first visible frame cannot
                                            // animate from the empty-position first tick.
                                            child: _hasPendingScroll
                                                ? const SizedBox.shrink()
                                                : _MiniIndexBar(
                                                    itemPositions:
                                                        _itemPositionsListener
                                                            .itemPositions,
                                                    userIndices:
                                                        _userMessageIndices(),
                                                    maxTicks: _indexBarMaxTicks,
                                                    faded: _indexPanelVisible,
                                                  ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  if (!_followLatest)
                                    Positioned(
                                      right: 12,
                                      bottom: 64,
                                      child: SizedBox.square(
                                        dimension: 48,
                                        child: FloatingActionButton.small(
                                          key: const ValueKey(
                                              'ai-scroll-latest'),
                                          heroTag: 'ai-scroll-latest',
                                          tooltip: '滚到最新消息',
                                          onPressed: () => setState(
                                              _scrollToBottomAfterFrame),
                                          child:
                                              const Icon(Icons.arrow_downward),
                                        ),
                                      ),
                                    ),
                                  _buildDownloadQueueButton(),
                                ],
                              ),
                            ),
                          ),
                    ),
                  ),

                  // 错误提示
                  if (_controller!.error != null) _buildErrorBanner(context),

                  // 113 号计划（D2/D4）：队列状态行在展开态移进面板，普通区留
                  // 展开瞬间量到的等高占位，消息区视口因此保持不变。
                  if (_composerExpanded)
                    SizedBox(height: _composerFrozenQueueHeight ?? 0)
                  else
                    KeyedSubtree(
                      key: _composerQueueKey,
                      child: _buildQueuedMessages(
                          context,
                          math.max(48,
                              math.min(144, bodyConstraints.maxHeight * .18))),
                    ),

                  // 输入框
                  //
                  // 113 号计划：普通输入区与展开面板共用同一套外壳 / 操作行
                  // 构建（_buildComposerArea → _buildComposerShellContent）。
                  // 展开态这里只返回普通态等高的空白占位，让消息区视口保持在
                  // 原位置；唯一的编辑器 Element 重挂到面板中部（D1/D4）。
                  KeyedSubtree(
                    key: _composerAreaKey,
                    child: _buildComposerArea(
                      context,
                      outerPadding: composerOuterPadding,
                      inputMaxHeight: composerInputMaxHeight,
                      compactComposer: compactComposer,
                      navBridge: navBridge,
                      bodyMaxHeight: bodyConstraints.maxHeight,
                    ),
                  ),
                ],
                ),
              ),
              // 111 号计划 v8：消息区顶部浮动标题胶囊。
              //
              // 独立成 body Stack 的一层（盖在消息区之上、抽屉之下），不进入
              // 消息列表所在的 Column，所以不改列表位置、锚点与
              // ScrollablePositionedList 配置。IgnorePointer 保证它不吃点击与
              // 手势；标题为空（新会话 / 索引里查不到）时整层不构建，避免留下一块
              // 透明层挡手。
              if (_conversationTitle != null)
                Positioned.fill(
                  top: 6,
                  child: Align(
                    // 与 v8 预览一致贴 body 顶部（= 消息区顶部）居中。
                    alignment: Alignment.topCenter,
                    child: IgnorePointer(
                      child: ExcludeSemantics(
                        excluding: !_showConversationTitle,
                        child: AnimatedOpacity(
                          opacity: _showConversationTitle ? 1.0 : 0.0,
                          duration: const Duration(milliseconds: 150),
                          child: _AiConversationTitle(
                            key: const ValueKey('ai-conversation-title'),
                            title: _conversationTitle!,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              // 113 号计划：展开输入面板层（D2）。层级固定为
              // 消息区+输入区 → 浮动标题 → **展开面板** → 侧栏 → 索引面板。
              // 高度取 bodyConstraints.maxHeight（AppBar 之下、键盘之上，D3），
              // 面板是覆盖层，不压缩消息区视口（D4，普通区由等高占位顶着）。
              if (_composerExpanded)
                Positioned.fill(
                  child: _buildComposerPanelLayer(
                    context,
                    bodyHeight: bodyConstraints.maxHeight,
                    outerPadding: composerOuterPadding,
                    queuedMaxHeight: math.max(48,
                        math.min(144, bodyConstraints.maxHeight * .18)),
                  ),
                ),
              // 111 号计划 v8：遮罩 + 侧栏。位置与遮罩透明度由 reveal 驱动，
              // reveal 归零时整层不构建（侧栏 State 随之销毁，下次打开重新
              // 查询余额与真实会话索引，与正式版"每次打开刷新"语义一致）。
              // 侧栏本体放在 child：跟手/吸附动画每帧只改 Positioned 的位移，
              // 不重建侧栏内容（长会话列表逐帧 rebuild 会掉帧）。
              AnimatedBuilder(
                animation: _drawerController,
                child: _ConversationDrawer(
                  width: drawerWidth,
                  currentId: _controller!.conversationId,
                  onClose: _closeDrawer,
                  onSelect: _switchConversation,
                  onNewConversation: _newConversation,
                  onRenamed: _onConversationRenamed,
                  onDeleting: _beforeDeleteConversation,
                ),
                builder: (context, child) {
                  final reveal = _drawerController.value;
                  if (reveal <= 0) return const SizedBox.shrink();
                  return Stack(children: [
                    Positioned(
                      top: 0,
                      bottom: 0,
                      left: drawerWidth * reveal,
                      right: 0,
                      child: _drawerDragArea(
                        drawerWidth,
                        scrim: ColoredBox(
                          color: scrimColor.withValues(alpha: 0.42 * reveal),
                        ),
                      ),
                    ),
                    Positioned(
                      top: 0,
                      bottom: 0,
                      width: drawerWidth,
                      left: drawerWidth * (reveal - 1),
                      child: FocusScope(
                        autofocus: true,
                        child: _drawerDragArea(drawerWidth, child: child),
                      ),
                    ),
                  ]);
                },
              ),
              // 15号计划：面板可见时铺一层遮罩，点击面板外区域关闭。
              // 用 opaque 而不是 translucent：translucent 会让这一下点击继续穿到
              // 下层气泡（结果卡片有 onTap 会跳详情页），"点外面关面板"变成
              // "点外面关面板并跳走"。与本文件既有提示词面板浮层（用 opaque）一致。
              // 关闭后恢复消息区的浮动操作。
              if (_indexPanelVisible)
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _closeIndexPanel,
                    child: const ColoredBox(color: Colors.transparent),
                  ),
                ),
              // 15号计划：索引面板本体，永远在最上层。
              // 条目只在面板可见时才构建；关闭时传空表，淡出那 160ms 由
              // _ConversationIndexPanel 用自己保留的 _renderEntries 快照继续渲染。
              _ConversationIndexPanel(
                visible: _indexPanelVisible,
                entries: _indexPanelVisible ? _buildIndexEntries() : const [],
                visibleIndices: _visibleIndices,
                onSelect: _jumpToIndexEntry,
                dragHoverIndex: _dragHoverIndex,
                longPressStartY: _longPressStartGlobal?.dy,
                panelScrollController: _panelScrollController,
                panelContentKey: _panelContentKey,
              ),
            ],
          );
        }),
      ),
    );
  }
}

/// 索引面板的一条：指向消息列表里的第 [index] 项。
///
/// [index] 与 ScrollablePositionedList 的 itemCount 同口径（即 _displayItems
/// 下标），可直接交给 ItemScrollController.jumpTo/scrollTo。
class _IndexEntry {
  const _IndexEntry({
    required this.index,
    required this.preview,
    required this.type,
  });

  final int index;
  final String preview;
  final AiChatMessageType type;
}

/// 17号计划步骤 12：右边缘常驻的迷你索引条。
///
/// N 根短横线，每根对应一条用户消息；当前位置那根同时**颜色更深 + 略长 + 略厚**
/// （三个维度叠加，单独任何一个幅度都很小，靠叠加做到一眼可辨）。
///
/// 性能约束（本步最大风险）：加深位置必须随主列表滚动常驻更新，但 15 号计划
/// 刻意只在面板可见期间挂 itemPositions 监听，理由是"itemPositions 每次滚动的
/// postFrame 都更新，常驻监听会把整页 setState 抬到与滚动同频"。因此这里用
/// [ValueListenableBuilder] **只重建这一小块**，绝不退回常驻 setState —— 否则
/// 滚动时整页（消息列表、气泡、输入区）每帧重建，还会与流式输出期间
/// _onControllerUpdate 的逐 token setState 叠加，必然掉帧。
///
/// 同理每次重建的计算必须廉价：只读一次 itemPositions 取最小可见 index，
/// 再对已缓存的 userIndices 做一次二分 + 一次除法，不遍历消息、不重算 entries。
class _MiniIndexBar extends StatelessWidget {
  const _MiniIndexBar({
    required this.itemPositions,
    required this.userIndices,
    required this.maxTicks,
    required this.faded,
  });

  /// 主列表可见项 notifier。只在 builder 内读，不 addListener。
  final ValueListenable<Iterable<ItemPosition>> itemPositions;

  /// 用户消息在 _displayItems 里的下标（升序），由父 State 缓存。
  final List<int> userIndices;

  /// 横线数上限；0 = 不限制。
  final int maxTicks;

  /// 面板打开期间淡出（沿用 15/16 号计划的行为）。
  final bool faded;

  /// 普通线与当前线的视觉规格。三个维度的差都控制在"一点点"。
  static const double _tickLength = 10;
  static const double _activeTickLength = 14;
  static const double _tickThickness = 1.5;
  static const double _activeTickThickness = 2.5;

  /// 每根线占用的固定竖向槽位。取 >= _activeTickThickness，
  /// 使加深/变细时槽位高度不变、整条不会随动画上下抖动。
  static const double _slotHeight = 3;

  /// 线之间的默认间距（够密集）；条目多时按可用高度自动收紧，下限 0。
  static const double _maxGap = 5;

  static const Duration _fadeDuration = Duration(milliseconds: 160);
  static const Duration _tickAnimDuration = Duration(milliseconds: 140);

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    // 空态：没有用户消息就什么都不画（命中区仍在，长按照旧能开面板）。
    if (userIndices.isEmpty) return const SizedBox.shrink();

    return AnimatedOpacity(
      opacity: faded ? 0.0 : 1.0,
      duration: _fadeDuration,
      child: Align(
        alignment: Alignment.centerRight,
        // 右端贴边（与旧胶囊同样留 2dp），长度差往内侧（左）延伸。
        child: Padding(
          padding: const EdgeInsets.only(right: 2),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final available = constraints.hasBoundedHeight
                  ? constraints.maxHeight
                  : double.infinity;
              final requested = maxTicks <= 0
                  ? userIndices.length
                  : math.min(userIndices.length, maxTicks);
              // 总高不超命中区：先按 _maxGap 算间距，放不下就收紧到 0。
              // 但槽位高度固定（_slotHeight），间距收到 0 之后仍有物理上限
              // available / _slotHeight——设置选「不限制」且会话很长时会超出：
              // 命中区高 480 时 161 根就装不下，实测 300 条用户消息溢出 420px
              // （Column 的 mainAxisSize.min 只让 Column 取子高之和，并不阻止
              // 溢出）。因此这里再收一道"装得下几根就画几根"。
              // 收紧后走的正是既有的"截断 + 百分比映射"路径，_activeTickIndex
              // 无需改：tickCount < userIndices.length 时它已按滚动进度映射。
              final fitCount = available.isFinite
                  ? (available / _slotHeight).floor()
                  : requested;
              final tickCount = math.min(requested, fitCount);
              if (tickCount <= 0) return const SizedBox.shrink();
              final gap = _resolveGap(tickCount, available);
              return ValueListenableBuilder<Iterable<ItemPosition>>(
                valueListenable: itemPositions,
                builder: (context, positions, _) {
                  final activeTick = _activeTickIndex(positions, tickCount);
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      for (var i = 0; i < tickCount; i++) ...[
                        if (i > 0) SizedBox(height: gap),
                        _buildTick(colorScheme, active: i == activeTick),
                      ],
                    ],
                  );
                },
              );
            },
          ),
        ),
      ),
    );
  }

  static double _resolveGap(int tickCount, double available) {
    if (tickCount <= 1 || !available.isFinite) return _maxGap;
    final slots = tickCount * _slotHeight;
    final gapRoom = (available - slots) / (tickCount - 1);
    return gapRoom.clamp(0.0, _maxGap).toDouble();
  }

  /// 当前该加深第几根线。
  ///
  /// 百分比取的是**滚动进度**（像滚动条滑块），而不是"视口顶端那条消息的序号"。
  /// 后者看似更直白，实际是错的：一屏能显示 k 条消息时，滚到最底部视口顶端也只
  /// 到第 (n-k) 条，百分比永远到不了 1.0——用户明明滑到尽头，索引条却停在 3/6。
  /// 因此分母用**可达范围** (n-1-可见跨度)，两端才都能到齐：
  /// 滚到顶 → 第一根，滚到底 → 最后一根。
  ///
  /// 未截断（用户消息数 <= 上限）时 tickCount == userIndices.length，
  /// 同一式子自然退化成 1:1 映射，不需要分支。
  ///
  /// 计算成本：两次二分 + 一次除法，不遍历消息、不重算 entries。
  int _activeTickIndex(Iterable<ItemPosition> positions, int tickCount) {
    if (tickCount <= 0) return -1;
    final userCount = userIndices.length;
    if (userCount <= 1 || positions.isEmpty) return 0;

    var topVisible = positions.first.index;
    var bottomVisible = positions.first.index;
    for (final p in positions) {
      if (p.index < topVisible) topVisible = p.index;
      if (p.index > bottomVisible) bottomVisible = p.index;
    }
    final topOrdinal = _userOrdinalAtOrBefore(topVisible);
    final bottomOrdinal = _userOrdinalAtOrBefore(bottomVisible);
    // 可见跨度（以用户消息条数计）；可达范围 = 总数-1 − 跨度。
    final visibleSpan = bottomOrdinal - topOrdinal;
    final reachable = userCount - 1 - visibleSpan;
    // 一屏装得下全部用户消息 → 没有滚动余量，固定加深第一根。
    if (reachable <= 0) return 0;
    final percent = (topOrdinal / reachable).clamp(0.0, 1.0);
    return (percent * (tickCount - 1)).round().clamp(0, tickCount - 1);
  }

  /// userIndices 里 <= [displayIndex] 的最后一个元素的序号（都比它大则取 0）。
  /// userIndices 升序，用二分，避免随滚动每帧线性扫描。
  int _userOrdinalAtOrBefore(int displayIndex) {
    var lo = 0;
    var hi = userIndices.length - 1;
    var result = 0;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (userIndices[mid] <= displayIndex) {
        result = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return result;
  }

  /// 一根线。长度/厚度/颜色三者都走 AnimatedContainer，滚动时平滑过渡不硬跳。
  /// 外层固定 _slotHeight 的槽位 + centerRight 对齐：厚度变化不挤动邻线，
  /// 长度变化只往左长。
  Widget _buildTick(ColorScheme colorScheme, {required bool active}) {
    return SizedBox(
      height: _slotHeight,
      child: Align(
        alignment: Alignment.centerRight,
        child: AnimatedContainer(
          duration: _tickAnimDuration,
          curve: Curves.easeOut,
          width: active ? _activeTickLength : _tickLength,
          height: active ? _activeTickThickness : _tickThickness,
          decoration: BoxDecoration(
            color: active
                ? colorScheme.primary
                : colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
            borderRadius: BorderRadius.circular(_activeTickThickness / 2),
          ),
        ),
      ),
    );
  }
}

/// 会话消息索引面板：右侧圆角卡片浮层，长按右边缘触发。
///
/// 自身不持有可见状态（由 _AiChatPageState 管），只负责：
/// 1. AnimatedOpacity 淡入淡出，淡出结束后彻底不渲染内容（省掉隐藏时的布局）；
/// 2. 打开时把第一个高亮条目滚进面板视口（长会话打开面板不至于停在顶部）；
/// 3. 16号计划：按长按起点纵坐标定位面板顶端；拖选期间显示更深高亮+竖线。
class _ConversationIndexPanel extends StatefulWidget {
  const _ConversationIndexPanel({
    required this.visible,
    required this.entries,
    required this.visibleIndices,
    required this.onSelect,
    required this.panelScrollController,
    required this.panelContentKey,
    this.dragHoverIndex,
    this.longPressStartY,
  });

  final bool visible;
  final List<_IndexEntry> entries;
  final Set<int> visibleIndices;
  final ValueChanged<_IndexEntry> onSelect;
  // 16号计划：滚动控制器提升到父 State，供 _indexFromGlobalY 计入偏移。
  final ScrollController panelScrollController;
  // 16号计划：面板内容区 Key，供坐标换算取 RenderBox。
  final GlobalKey panelContentKey;
  // 16号计划：拖动中悬停的消息 index（null=非拖选状态）。
  final int? dragHoverIndex;
  // 16号计划：长按起始点的全局 Y（用于对齐面板顶端），null 时用默认 top:8。
  final double? longPressStartY;

  @override
  State<_ConversationIndexPanel> createState() =>
      _ConversationIndexPanelState();
}

class _ConversationIndexPanelState extends State<_ConversationIndexPanel> {
  // rowExtent 改为 static（内部+父State均可访问，避免重复常量声明）。
  static const double rowExtent = 52;
  static const Duration _fadeDuration = Duration(milliseconds: 160);

  /// 17号计划步骤 9：输入区预留高度（132 = 旧算式 116+16 的总量）。
  static const double _inputAreaReserve = 265;

  /// 面板与可用区上/下边界的留白。
  static const double _panelEdgeMargin = 8;

  /// 17号计划步骤 9：面板最大高度占可用高度的比例（用户拍板"约 60%"）。
  static const double _panelMaxHeightRatio = 0.6;

  /// 是否需要渲染面板内容。可见时立即置 true；隐藏时等淡出动画结束再置 false，
  /// 这样关闭有过渡、关闭后又不留下常驻的 ListView 布局开销。
  bool _rendered = false;

  /// 首帧透明度。面板刚进入渲染时先给 0，下一帧再升到 1，
  /// 否则 AnimatedOpacity 首次构建就等于目标值、淡入动画会被跳过。
  bool _fadedIn = false;

  /// 面板打开时缓存的 longPressStartY。
  ///
  /// 父 State 在 onLongPressEnd 里会把 _longPressStartGlobal 清成 null（同步于
  /// 跳转逻辑），导致面板在淡出的 160ms 里用 null 退化到 top:8，出现位置跳动。
  /// 这里在面板 visible false→true 时缓存一份，整个开/关周期内不再变化，
  /// 保证面板位置从打开到完全淡出始终一致。
  double? _openedAtY;

  /// 真正用于渲染的条目快照。关闭后父组件不再构建条目（传空表），但淡出动画
  /// 还要跑 160ms，直接读 widget.entries 会让面板内容在淡出途中塌成
  /// "暂无可索引的消息"。因此只在可见期间同步，淡出用最后一份快照，
  /// 淡出结束（_rendered=false）时清掉，不长期持有旧会话的条目。
  List<_IndexEntry> _renderEntries = const [];

  @override
  void didUpdateWidget(_ConversationIndexPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible) _renderEntries = widget.entries;
    if (widget.visible && !oldWidget.visible) {
      _openedAtY = widget.longPressStartY; // 打开时缓存位置，避免父State清null后位置跳变
      _rendered = true;
      _fadedIn = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !widget.visible) return;
        setState(() => _fadedIn = true);
        _revealActiveEntry();
      });
    }
  }

  @override
  void dispose() {
    // panelScrollController 已提升到父 State，生命周期由父管理，此处不 dispose。
    super.dispose();
  }

  /// 打开面板时把高亮条目滚进视口中部。行高固定（rowExtent）所以能直接算，
  /// 不需要测量。
  void _revealActiveEntry() {
    final sc = widget.panelScrollController;
    if (!sc.hasClients) return;
    final activeRow = _renderEntries
        .indexWhere((e) => widget.visibleIndices.contains(e.index));
    if (activeRow < 0) return;
    final position = sc.position;
    final target =
        activeRow * rowExtent - (position.viewportDimension - rowExtent) / 2;
    sc.jumpTo(
      target.clamp(position.minScrollExtent, position.maxScrollExtent),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_rendered) return const SizedBox.shrink();
    final colorScheme = Theme.of(context).colorScheme;
    final mediaQuery = MediaQuery.of(context);
    final safeTop = mediaQuery.padding.top;
    final bottomInset =
        mediaQuery.viewInsets.bottom + mediaQuery.padding.bottom;
    final screenHeight = mediaQuery.size.height;

    // 16号计划：面板顶端对齐到长按起点，让手指落在第一行附近。
    // 若 longPressStartY == null（普通点击打开，已被删除；此处只作兜底），
    // 退化到默认 top:8。
    //
    // 17号计划步骤 1+9：以下算式全部在 **body-Stack 坐标系** 里做。
    // 旧算式直接拿 screenHeight 减安全区当可用高度，却把结果用在 Positioned.top
    // 上——而 Positioned 的原点在 AppBar 下方，两者差了一整个 toolbar 高度，
    // 于是面板底边算出来"还在屏内"，实际已经压到输入区（用户反馈的"有点靠底"）。
    // AppBar 无 toolbarHeight/bottom 覆写，body 顶端恒为 safeTop + kToolbarHeight。
    final entries = _renderEntries;
    final bodyHeight = screenHeight - safeTop - kToolbarHeight - bottomInset;
    // 可用高度 = body 高度 − 输入区预留；下限兜住极窄视口，避免负数。
    final usableHeight = math.max(
      bodyHeight - _inputAreaReserve,
      rowExtent + _panelEdgeMargin * 2,
    );
    // 面板高度：内容全高与"可用高度 60%"取小，再兜一行。
    // 这个值同时是内容区的高度上限——ConstrainedBox 靠它把 Stack 下发的
    // 无界高度约束收成有界，_buildContent 的 listHeight 才会小于内容全高，
    // maxScrollExtent 才不再恒为 0（详见 build 返回值处的 ConstrainedBox）。
    final maxPanelHeight = usableHeight * _panelMaxHeightRatio;
    // 空态（没有可索引消息）不能按 rowExtent 兜底：空态内容是一行文案 +
    // 上下各 16 的 padding，标准字号需 49dp 已经贴着 52 的上限，字号一放大
    // 文案就折行——特大字号（1.25）实测需 74dp，被 52 压出 RenderFlex 溢出。
    // 空态没有列表、不需要可滚动余量，上限的唯一职责是"不超出可用区"，
    // 因此直接用 maxPanelHeight，让内容自己决定高度（Column 是 mainAxisSize.min）。
    final panelActualHeight = entries.isEmpty
        ? maxPanelHeight
        : math
            .min(entries.length * rowExtent, maxPanelHeight)
            .clamp(rowExtent, double.infinity)
            .toDouble();
    double top;
    if (_openedAtY != null) {
      // 用打开时缓存的坐标，而非 widget.longPressStartY（父State在松手后会清null）。
      final localY = _openedAtY! - safeTop - kToolbarHeight;
      top = localY - rowExtent / 2;
      // 下界收紧：面板底边不得越过"可用高度"下沿（即输入区上方留白处）。
      final maxTop = usableHeight - panelActualHeight - _panelEdgeMargin;
      top = top.clamp(
        _panelEdgeMargin,
        math.max(_panelEdgeMargin, maxTop),
      );
    } else {
      top = _panelEdgeMargin;
    }

    return Positioned(
      top: top,
      right: 8,
      child: IgnorePointer(
        ignoring: !widget.visible,
        child: AnimatedOpacity(
          opacity: widget.visible && _fadedIn ? 1.0 : 0.0,
          duration: _fadeDuration,
          curve: Curves.easeOut,
          onEnd: () {
            // 淡出结束后停止渲染内容；淡入结束不动（_rendered 已是 true）。
            if (!widget.visible && _rendered && mounted) {
              setState(() {
                _rendered = false;
                _renderEntries = const [];
              });
            }
          },
          // 面板自身吞掉点击，避免点在面板空白处穿到下层遮罩把面板关掉。
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {},
            child: Semantics(
              label: '消息索引面板',
              container: true,
              child: Material(
                elevation: 10,
                borderRadius: BorderRadius.circular(16),
                clipBehavior: Clip.antiAlias,
                color: colorScheme.surfaceContainer,
                // 17号计划步骤 1：面板根节点是 Positioned(top:, right:)，只给单侧
                // 定位、不给 height/bottom，RenderStack 因此下发 0..∞ 的高度约束，
                // _buildContent 的 LayoutBuilder 拿到 hasBoundedHeight == false，
                // maxHeight 退化成内容全高 → 视口高度 == 内容高度 →
                // maxScrollExtent 恒为 0，面板超出屏幕的部分被 Clip 裁掉且滚不到。
                // 这里补一层 ConstrainedBox 把无界约束收成有界：
                // 选它而不是"把上限当参数传进 _buildContent 取 min"，因为约束是
                // 真正落在布局层的，LayoutBuilder 与将来任何嵌套子树都能看到同一个
                // 上限，也保证 Material 自身不会超出可用区（传参只能管住 listHeight，
                // 日后在 Column 里加标题栏之类的兄弟节点仍会溢出）。
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: panelActualHeight),
                  child: _buildContent(context, colorScheme),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildContent(BuildContext context, ColorScheme colorScheme) {
    return LayoutBuilder(
      builder: (context, constraints) {
        // 宽度取"实际可用宽度"而不是 MediaQuery.size：页面可能被放进受约束的
        // 容器（分屏、桌面窄窗、外层 SizedBox），窗口宽度不等于这里的可用宽度。
        // 最宽 200dp，窄屏按可用宽度的 62% 收缩，下限 120dp 仍能读出预览文本；
        // 可用宽度本身小于 120dp 时以可用宽度为准，避免溢出。
        final available =
            constraints.hasBoundedWidth ? constraints.maxWidth : 200.0;
        final panelWidth = (available * 0.62)
            .clamp(math.min(120.0, available), 200.0)
            .toDouble();
        // 16号计划：去掉标题栏，高度只计条目行。
        // 用 itemExtent + 定高，避免 shrinkWrap 在长会话里一次性构建全部条目。
        final entries = _renderEntries;
        final desired = entries.length * rowExtent;
        final maxHeight =
            constraints.hasBoundedHeight ? constraints.maxHeight : desired;
        final listHeight = math.min(desired, maxHeight).clamp(0.0, maxHeight);
        return SizedBox(
          width: panelWidth,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (entries.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 16,
                  ),
                  child: Text(
                    '暂无可索引的消息',
                    style: TextStyle(
                      fontSize: 12,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              else
                SizedBox(
                  height: listHeight,
                  child: KeyedSubtree(
                    key: widget.panelContentKey,
                    child: ListView.builder(
                      controller: widget.panelScrollController,
                      padding: EdgeInsets.zero,
                      itemExtent: rowExtent,
                      itemCount: entries.length,
                      itemBuilder: (context, i) => _buildRow(
                        colorScheme,
                        entries[i],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildRow(ColorScheme colorScheme, _IndexEntry entry) {
    final isUser = entry.type == AiChatMessageType.user;
    // 16号计划：拖选高亮优先级高于可见高亮——拖到哪条就深色+竖线。
    final isDragHover =
        widget.dragHoverIndex != null && entry.index == widget.dragHoverIndex;
    final isVisible =
        widget.visibleIndices.contains(entry.index) && !isDragHover;
    final roleLabel = isUser ? '我' : 'AI';
    // SizedBox + clipBehavior 双保险：
    // Stack 默认 fit:loose，文本换行时 Material 会比 rowExtent 高，
    // Positioned(bottom:0) 的竖线随之溢出到上下行。
    // SizedBox 把高度钉死在 rowExtent，Stack 的 Clip.hardEdge 裁掉溢出部分。
    return SizedBox(
      height: rowExtent,
      child: MergeSemantics(
        child: Semantics(
          button: true,
          label: '$roleLabel：${entry.preview}',
          child: Stack(
            clipBehavior: Clip.hardEdge,
            children: [
              // Positioned.fill 让 Material 撑满整行：高亮背景盖住全行，
              // 内容（图标 + 预览）竖向居中——单行预览不再贴顶留出
              // "空换行"似的下半截。
              Positioned.fill(
                child: Material(
                  color: isDragHover
                      ? colorScheme.primary.withValues(alpha: 0.28)
                      : isVisible
                          ? colorScheme.primary.withValues(alpha: 0.14)
                          : Colors.transparent,
                  child: InkWell(
                    onTap: () => widget.onSelect(entry),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: ExcludeSemantics(
                        child: Row(
                          // 默认 center：图标与文本随行高竖向居中。
                          children: [
                            Icon(
                              isUser
                                  ? Icons.person_outline
                                  : Icons.smart_toy_outlined,
                              size: 16,
                              color: (isDragHover || isVisible)
                                  ? colorScheme.primary
                                  : colorScheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                entry.preview,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  height: 1.3,
                                  fontWeight: (isDragHover || isVisible)
                                      ? FontWeight.w600
                                      : FontWeight.normal,
                                  color: (isDragHover || isVisible)
                                      ? colorScheme.primary
                                      : colorScheme.onSurface
                                          .withValues(alpha: 0.8),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              // 拖选时左侧显示 2dp 竖线，明确标识当前拖选目标。
              if (isDragHover)
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  child: Container(
                    width: 2,
                    decoration: BoxDecoration(
                      color: colorScheme.primary,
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

/// 渲染分组：单条消息或同名工具多次调用分组
sealed class _DisplayItem {}

class _SingleItem extends _DisplayItem {
  final AiChatMessage message;
  _SingleItem(this.message);
}

class _ToolGroup extends _DisplayItem {
  final String toolName;
  final List<AiChatMessage> messages;
  _ToolGroup({required this.toolName, required this.messages});

  int get callCount =>
      messages.where((m) => m.type == AiChatMessageType.toolCall).length;
}

/// 112 号计划：连续的工具 / 思考步骤归并成的一次「运行」。
///
/// 折叠态只渲染最后一步的样式 + ` · 共 N 步`；点击后逐条还原成员，成员各自
/// 仍可单独展开。成员定义与边界见 [_mergeToolRuns]：正文 assistant 是边界、
/// resultList 结果卡不纳入（计划决策 D1）、user / error / system 也是边界。
class _ToolRun extends _DisplayItem {
  _ToolRun(this.messages);

  /// 按会话顺序排列的成员：toolCall / toolResult / 只有思考的 assistant。
  final List<AiChatMessage> messages;

  int get stepCount => messages.length;

  AiChatMessage get lastMessage => messages.last;
}

/// 112 号计划：判断一条 display item 是否属于「工具 / 思考运行」。
///
/// 「只有思考」的 assistant 仅在其思考可渲染时算成员：设置 188 关掉后正文不
/// 渲染，把它折进 run 会凭空造出一条点开能看内容的「思考过程」行，等于绕过 188。
bool _isToolRunMember(_DisplayItem item, {required bool reasoningVisible}) {
  if (item is! _SingleItem) return false;
  final msg = item.message;
  switch (msg.type) {
    case AiChatMessageType.toolCall:
    case AiChatMessageType.toolResult:
      return true;
    case AiChatMessageType.assistant:
      return reasoningVisible &&
          msg.text.trim().isEmpty &&
          (msg.reasoningText?.trim().isNotEmpty ?? false);
    case AiChatMessageType.user:
    case AiChatMessageType.resultList:
    case AiChatMessageType.error:
    case AiChatMessageType.system:
      return false;
  }
}

/// 112 号计划：把连续的工具 / 思考步骤归并成 [_ToolRun]。
///
/// 归并规则（计划 §3 P0）：
/// * 成员：toolCall / toolResult，以及「只有思考、没有正文」的 assistant；
/// * 边界：user、有正文的 assistant、error、system、resultList、列表结束；
/// * 门槛：成员数 >= 2 才折叠（决策 D3），单条保持原样渲染；
/// * 流式：① 成员含当前流式消息时不折叠；② run 尾部紧邻的下一项就是当前流式
///   assistant 时也不折叠——后者专防「正文首字到达那一帧」：该 assistant 刚从
///   「只有思考」变成 run 边界，此时若折叠，run 会缩成一条、其后所有行整体上移，
///   产生可见跳变（计划 §3 P0「补边界缺口」）。注意 [items] 是归并**前**的
///   `_buildDisplayItems` 输出，`streamingMessage` 用 identical 判等——消息实例
///   在流式期间整体替换，只有身份相等才是同一条正在生成的 assistant。
List<_DisplayItem> _mergeToolRuns(
  List<_DisplayItem> items, {
  required bool reasoningVisible,
  AiChatMessage? streamingMessage,
}) {
  bool isMember(_DisplayItem item) =>
      _isToolRunMember(item, reasoningVisible: reasoningVisible);

  final merged = <_DisplayItem>[];
  var i = 0;
  while (i < items.length) {
    if (!isMember(items[i])) {
      merged.add(items[i]);
      i++;
      continue;
    }
    final members = <AiChatMessage>[];
    var j = i;
    while (j < items.length && isMember(items[j])) {
      members.add((items[j] as _SingleItem).message);
      j++;
    }
    final containsStreaming = streamingMessage != null &&
        members.any((m) => identical(m, streamingMessage));
    final nextIsStreamingAssistant = j < items.length &&
        streamingMessage != null &&
        items[j] is _SingleItem &&
        identical((items[j] as _SingleItem).message, streamingMessage);
    if (members.length >= 2 &&
        !containsStreaming &&
        !nextIsStreamingAssistant) {
      merged.add(_ToolRun(members));
    } else {
      // 不折叠：原样保留这一段（含单条成员），与改动前的逐条渲染完全一致。
      merged.addAll(items.sublist(i, j));
    }
    i = j;
  }
  return merged;
}

/// 112 号计划：`_buildDisplayItems` 的纯函数本体。
///
/// 与 State 解耦便于测试直接验证归并 / 流式边界（页面级测试无法构造真实流式
/// controller）；build 与 [_itemCountOf] 都走这里。
List<_DisplayItem> _buildDisplayItemsForLayout(
  List<AiChatMessage> messages, {
  required bool foldEnabled,
  required bool reasoningVisible,
  AiChatMessage? streamingMessage,
}) {
  final result = <_DisplayItem>[];
  int i = 0;
  while (i < messages.length) {
    final msg = messages[i];
    if (msg.type == AiChatMessageType.toolCall) {
      final toolName = msg.toolName!;
      final groupMsgs = <AiChatMessage>[msg];
      int j = i + 1;
      while (j < messages.length) {
        final next = messages[j];
        if (next.type == AiChatMessageType.toolResult &&
            next.toolName == toolName) {
          groupMsgs.add(next);
          j++;
          if (j < messages.length &&
              messages[j].type == AiChatMessageType.toolCall &&
              messages[j].toolName == toolName) {
            groupMsgs.add(messages[j]);
            j++;
          } else {
            break;
          }
        } else {
          break;
        }
      }
      // 112 号计划：开关开启时不再生成 _ToolGroup——run 会吸收连续工具，
      // 禁止「run 与 toolGroup 双层折叠」导致同一工具点不开（计划 §3 P0 第 6 条）。
      if (groupMsgs.length >= 4 && !foldEnabled) {
        result.add(_ToolGroup(toolName: toolName, messages: groupMsgs));
      } else {
        for (final m in groupMsgs) {
          result.add(_SingleItem(m));
        }
      }
      i = j;
    } else {
      result.add(_SingleItem(msg));
      i++;
    }
  }
  if (!foldEnabled) return result;
  return _mergeToolRuns(
    result,
    reasoningVisible: reasoningVisible,
    streamingMessage: streamingMessage,
  );
}

/// 112 号计划：给 widget 测试用的归并结果快照。
///
/// 返回每个 display item 的稳定描述（`run:N` / `group:name:N` / `single:type`）。
/// 流式消息只能由 `AiConversationController` 产生，页面级测试无法构造；这里
/// 暴露与 build 完全相同的归并结果，用于验证「流式不折叠」两条边界。
@visibleForTesting
List<String> debugToolRunLayoutForTesting(
  List<AiChatMessage> messages, {
  AiChatMessage? streamingMessage,
}) {
  final items = _buildDisplayItemsForLayout(
    messages,
    foldEnabled: isAiToolRunFoldEnabled,
    reasoningVisible: appdata.settings[aiShowReasoningSettingIndex] == '1',
    streamingMessage: streamingMessage,
  );
  return items.map((item) {
    if (item is _ToolRun) return 'run:${item.stepCount}';
    if (item is _ToolGroup) return 'group:${item.toolName}:${item.messages.length}';
    return 'single:${(item as _SingleItem).message.type.name}';
  }).toList(growable: false);
}

Widget _buildSelectableUserText(
  AiChatMessage message,
  ColorScheme colorScheme,
) {
  final normalStyle = TextStyle(color: colorScheme.onPrimaryContainer);
  final names = message.promptTagNames
      .map((name) => name.replaceFirst(RegExp(r'^#'), ''))
      .where((name) => name.isNotEmpty)
      .toSet()
      .toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  if (names.isEmpty) {
    return SelectableText(message.text, style: normalStyle);
  }

  final alternatives = names.map(RegExp.escape).join('|');
  final regex = RegExp(
    '(^|$_promptTagBoundaryPattern)(#(?:$alternatives))'
    '(?=$_promptTagBoundaryPattern|\$)',
    multiLine: true,
  );
  final spans = <InlineSpan>[];
  var cursor = 0;
  for (final match in regex.allMatches(message.text)) {
    final prefixLength = match.group(1)?.length ?? 0;
    final tokenStart = match.start + prefixLength;
    if (tokenStart > cursor) {
      spans.add(TextSpan(text: message.text.substring(cursor, tokenStart)));
    }
    spans.add(
      TextSpan(
        text: message.text.substring(tokenStart, match.end),
        style: TextStyle(
          color: colorScheme.primary,
          fontWeight: FontWeight.bold,
          backgroundColor: colorScheme.primary.withValues(alpha: 0.12),
        ),
      ),
    );
    cursor = match.end;
  }
  if (cursor == 0) {
    return SelectableText(message.text, style: normalStyle);
  }
  if (cursor < message.text.length) {
    spans.add(TextSpan(text: message.text.substring(cursor)));
  }
  return SelectableText.rich(TextSpan(style: normalStyle, children: spans));
}

/// 15轮03号计划：用户气泡里的附件缩略图。文件缺失（被清理/目录改动）时
/// 显示灰底占位；点击 push 全屏预览页（Hero 过渡）。
class _AttachmentThumb extends StatelessWidget {
  const _AttachmentThumb({
    required this.relativePath,
    required this.createdAt,
  });

  final String relativePath;
  final DateTime createdAt;

  /// 同图多次发送不撞 tag：相对路径 + 消息创建时间共同构成唯一 tag。
  String get _heroTag =>
      'ai_attachment_${relativePath}_${createdAt.microsecondsSinceEpoch}';

  @override
  Widget build(BuildContext context) {
    final file = File(resolveAiAttachmentPath(relativePath));
    return GestureDetector(
      onTap: () {
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => _AiAttachmentPreviewPage(
              imageProvider: FileImage(file),
              heroTag: _heroTag,
            ),
          ),
        );
      },
      child: Hero(
        tag: _heroTag,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Image.file(
            file,
            width: 120,
            height: 120,
            fit: BoxFit.cover,
            errorBuilder: (context, _, __) => Container(
              width: 120,
              height: 120,
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.broken_image_outlined),
                  const SizedBox(height: 4),
                  Text(
                    '图片已清理'.tl,
                    style: const TextStyle(fontSize: 11),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 15轮03号计划：附件全屏预览页。照抄 local_comic_detail_page.dart 的
/// _CoverPreviewPage（Scaffold + AppBar + Hero + PhotoView，minScale
/// `contained * 0.9`，loading/error builder 同款）。
class _AiAttachmentPreviewPage extends StatelessWidget {
  const _AiAttachmentPreviewPage({
    required this.imageProvider,
    required this.heroTag,
  });

  final ImageProvider<Object> imageProvider;
  final String heroTag;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('图片'.tl),
      ),
      body: Hero(
        tag: heroTag,
        child: PhotoView(
          minScale: PhotoViewComputedScale.contained * 0.9,
          imageProvider: imageProvider,
          filterQuality: FilterQuality.medium,
          loadingBuilder: (context, event) {
            return const ColoredBox(
              color: Colors.black,
              child: Center(child: CircularProgressIndicator()),
            );
          },
          errorBuilder: (context, error, stackTrace, retry) {
            return ColoredBox(
              color: Colors.black,
              child: Center(
                child: IconButton(
                  tooltip: '重试'.tl,
                  color: Colors.white,
                  icon: const Icon(Icons.refresh),
                  onPressed: retry,
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// 消息气泡
class _MessageBubble extends StatelessWidget {
  const _MessageBubble({required this.message, this.streaming = false});

  final AiChatMessage message;

  /// 15轮06号计划：该条是否为“流式进行中”的那条消息（决定思考块自动展开）。
  final bool streaming;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    switch (message.type) {
      case AiChatMessageType.user:
        // 本轮识别到的标签 + 本轮仍长期生效但未被再次识别的标签，合并去重后
        // 统一展示，避免长期标签发过一次就从气泡里消失。
        // 正文内联高亮（_buildSelectableUserText）仍只吃 promptTagNames：长期标签
        // 在后续消息正文里并不存在 `#标签` 字面 token。
        final tagNames = <String>[
          ...message.promptTagNames,
          ...message.activePersistentTagNames,
        ]
            .map((name) => name.replaceFirst(RegExp(r'^#'), ''))
            .where((name) => name.isNotEmpty)
            .toSet()
            .toList();
        // 111 号计划：用户气泡外观保持不变；只加选区边界标记。mouseOnly：
        // 桌面鼠标拖选不被右滑开栏手势截获，触摸横拖仍交给开栏手势（v8 同款）。
        return _KeepContentDrag(
          mouseOnly: true,
          child: Align(
          alignment: Alignment.centerRight,
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 4),
            padding: const EdgeInsets.all(12),
            constraints: BoxConstraints(
              maxWidth: MediaQuery.of(context).size.width * 0.7,
            ),
            decoration: BoxDecoration(
              color: colorScheme.primaryContainer,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildSelectableUserText(message, colorScheme),
                // 15轮03号计划（决策D 展示面）：附件缩略图，点击全屏预览。
                if (message.attachmentPaths.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final relative in message.attachmentPaths)
                        _AttachmentThumb(
                          relativePath: relative,
                          createdAt: message.createdAt,
                        ),
                    ],
                  ),
                ],
                if (tagNames.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 4,
                    runSpacing: 4,
                    children: [
                      for (final name in tagNames)
                        Text(
                          '#$name',
                          style: TextStyle(
                            fontSize: 11,
                            color: colorScheme.onPrimaryContainer
                                .withValues(alpha: 0.65),
                          ),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
        );

      case AiChatMessageType.assistant:
        // 111 号计划 v8：助手正文去掉 secondaryContainer 外层气泡，按裸排版直接
        // 铺正文（v8 `_MessageView` / `_AssistantMarkdown` 的口径：bodyLarge、
        // 行高 1.55、标题/列表/代码/表格样式随主题）。宽度不再按"有无表格"在
        // 70%/95% 屏宽之间切换，改为限宽 880 的居中栏。
        final markdownBase = Theme.of(context).textTheme;
        final bodyStyle = markdownBase.bodyLarge
            ?.copyWith(color: colorScheme.onSurface, height: 1.55);
        TextStyle? heading(TextStyle? style) => style?.copyWith(
              color: colorScheme.onSurface,
              fontWeight: FontWeight.w700,
            );
        final screenWidth = MediaQuery.sizeOf(context).width;
        // 15轮06号计划：思考块。渲染与否由设置147控制（关掉只是不渲染，
        // 内容照常接收+存档）。
        final reasoningText = message.reasoningText;
        final showReasoning = reasoningText != null &&
            reasoningText.isNotEmpty &&
            appdata.settings[aiShowReasoningSettingIndex] == '1';
        // 112 号计划 P1：垂直 4 必须留在外层（正文与思考行的上下间距），水平
        // 内缩只给正文——思考行/折叠行不再吃 8/20 的外缩，手机端 chevron 因此
        // 与工具行对齐（距屏右 11px）；正文排版宽度不变。宽屏正文仍是 880
        // 居中栏，本计划不以宽屏对齐为验收口径。
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showReasoning)
                _KeepContentDrag(
                  mouseOnly: true,
                  child: AiReasoningSection(
                    reasoningText: reasoningText,
                    streaming: streaming,
                    hasContent: message.text.trim().isNotEmpty,
                  ),
                ),
              Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: screenWidth < 600 ? 8 : 20,
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 880),
                    child: SizedBox(
                      width: double.infinity,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          // 正文选区边界（v8 的 `_KeepContentDrag`）：桌面鼠标
                          // 拖选不被右滑开栏手势截获；触摸横拖让给开栏手势，手机
                          // 从正文右滑能打开侧栏（此前一律让位导致正文上无处起手）。
                          _KeepContentDrag(
                            mouseOnly: true,
                            child: SelectionArea(
                              child: MarkdownBody(
                                data: message.text,
                                fitContent: false,
                                styleSheet: MarkdownStyleSheet.fromTheme(
                                        Theme.of(context))
                                    .copyWith(
                                  p: bodyStyle,
                                  h2: heading(markdownBase.titleLarge),
                                  h3: heading(markdownBase.titleMedium),
                                  listBullet: bodyStyle?.copyWith(
                                      color: colorScheme.onSurfaceVariant),
                                  blockSpacing: 8,
                                  code: markdownBase.bodyMedium?.copyWith(
                                    color: colorScheme.onSurface,
                                    backgroundColor:
                                        colorScheme.surfaceContainerHigh,
                                    fontFamily: 'monospace',
                                  ),
                                  codeblockPadding: const EdgeInsets.all(12),
                                  codeblockDecoration: BoxDecoration(
                                    color: colorScheme.surfaceContainerHigh,
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  tableHead: heading(markdownBase.bodyMedium),
                                  tableBody: markdownBase.bodyMedium
                                      ?.copyWith(color: colorScheme.onSurface),
                                  tableColumnWidth: const FlexColumnWidth(),
                                  tableCellsPadding:
                                      const EdgeInsets.symmetric(
                                          horizontal: 8, vertical: 7),
                                  tableBorder: TableBorder(
                                    horizontalInside: BorderSide(
                                        color: colorScheme.outlineVariant),
                                    bottom: BorderSide(
                                        color: colorScheme.outlineVariant),
                                  ),
                                ),
                                selectable: false,
                                softLineBreak: true,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );

      case AiChatMessageType.toolCall:
        return AiToolResultCard(
          toolName: message.toolName!,
          toolArgs: message.toolArgs,
          isResult: false,
        );

      case AiChatMessageType.toolResult:
        return AiToolResultCard(
          toolName: message.toolName!,
          resultText: message.text,
          resultData: message.toolData,
          isResult: true,
        );

      case AiChatMessageType.error:
        return Container(
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: colorScheme.errorContainer,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              Icon(Icons.error_outline, color: colorScheme.onErrorContainer),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  message.text,
                  style: TextStyle(color: colorScheme.onErrorContainer),
                ),
              ),
            ],
          ),
        );

      case AiChatMessageType.resultList:
        // 结果卡有横向滚动，起手不得被右滑开栏抢走。
        return _KeepContentDrag(child: AiResultListEntryCard(message: message));

      case AiChatMessageType.system:
        final data = message.toolData;
        if (data is! Map || data['queued_id'] == null) {
          return const SizedBox.shrink();
        }
        final raw = data['queued_text']?.toString() ?? '';
        // 待发消息卡同样承载可选文字（SelectableText），按文字内容处理：
        // 鼠标拖选优先，触摸横拖交给开栏手势。
        return _KeepContentDrag(
          mouseOnly: true,
          child: Card(
            key: ValueKey('ai-pending-${data['queued_id']}'),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Expanded(child: Text(message.text)),
                      IconButton(
                          tooltip: '复制待发正文',
                          onPressed: () =>
                              Clipboard.setData(ClipboardData(text: raw)),
                          icon: const Icon(Icons.copy)),
                    ]),
                    SelectableText(raw),
                  ]),
            ),
          ),
        );
    }
  }
}

/// 15轮06号计划：assistant 气泡内的思考过程折叠块。
///
/// 折叠状态机（_userChoice == null 时全自动）：
/// - 自动值 = streaming && !hasContent：流式思考期展开；正文首字到达那一帧
///   hasContent 翻 true → 自动值变 false，即“思考完自动折叠”——不需要显式
///   翻转状态，也不在流式期间反复切换（性能护栏：折叠只在 content 首字
///   到达的同一帧发生一次，此时正文尚短，高度突变被贴底跟随的 200dp 容差
///   + 该次 notify 触发的 animateTo 吸收）。
/// - 用户点击后 _userChoice 接管，自动逻辑不再覆盖（流式中手动展开/收起
///   都被尊重）。
/// - 列表 item 滚远回收后 State 重建，_userChoice 归 null（历史消息
///   streaming=false → 默认折叠），与 _ToolGroupCardState._expanded 现状一致。
///
/// 公开类而非私有：本文件其余折叠卡（AiToolResultCard）同为公开，且
/// widget 测试需直接泵该 widget（见 test/ai_reasoning_section_test.dart）。
class AiReasoningSection extends StatefulWidget {
  const AiReasoningSection({
    super.key,
    required this.reasoningText,
    required this.streaming,
    required this.hasContent,
  });

  final String reasoningText;
  final bool streaming;
  final bool hasContent;

  @override
  State<AiReasoningSection> createState() => _AiReasoningSectionState();
}

class _AiReasoningSectionState extends State<AiReasoningSection> {
  bool? _userChoice;

  bool get _expanded => _userChoice ?? (widget.streaming && !widget.hasContent);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final muted =
        theme.textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant);
    final thinkingLive = widget.streaming && !widget.hasContent;
    // 111 号计划 v8：思考摘要改为可折叠提示行（图标 + label · summary 单行、
    // 右侧 chevron、整行点击切换）。折叠状态机、自动展开（流式思考期）与
    // 「点击折叠 / 长按选择共存」行为全部保留。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          button: true,
          expanded: _expanded,
          child: SelectionContainer.disabled(
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => setState(() => _userChoice = !_expanded),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 7),
                child: Row(
                  children: [
                    Icon(Icons.psychology_outlined,
                        size: 16, color: colors.onSurfaceVariant),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        thinkingLive ? '思考中…' : '思考过程',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: muted,
                      ),
                    ),
                    if (thinkingLive) ...[
                      const SizedBox(width: 6),
                      SizedBox(
                        width: 10,
                        height: 10,
                        child: CircularProgressIndicator(
                            strokeWidth: 1.5,
                            color: colors.onSurfaceVariant),
                      ),
                    ],
                    Icon(
                      _expanded ? Icons.expand_less : Icons.expand_more,
                      size: 18,
                      color: colors.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (_expanded)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 3, 0, 8),
            child: Padding(
              padding: const EdgeInsets.only(left: 20),
              // 点击折叠 + 长按自由选择共存：SelectableText.onTap 只在
              // “无拖动的单击抬起”时触发（→ 收起）；长按走其自带的选词 +
              // 选择柄拖拽；桌面端鼠标按下+拖动是拖选（不触发 onTap），单击收起。
              child: SelectableText(
                widget.reasoningText,
                onTap: () => setState(() => _userChoice = false),
                style: muted,
              ),
            ),
          ),
      ],
    );
  }
}

/// 同名工具多次调用折叠卡片
class _ToolGroupCard extends StatefulWidget {
  const _ToolGroupCard({required this.group});
  final _ToolGroup group;

  @override
  State<_ToolGroupCard> createState() => _ToolGroupCardState();
}

class _ToolGroupCardState extends State<_ToolGroupCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final muted =
        theme.textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant);
    final group = widget.group;
    final callCount = group.callCount;

    // 111 号计划 v8：同名工具多次调用仍是可折叠提示行（消息与工具分组语义
    // 保留），外壳换成「图标 + label · summary 单行 + chevron」。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: true,
          expanded: _expanded,
          child: SelectionContainer.disabled(
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => setState(() => _expanded = !_expanded),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 7),
                child: Row(
                  children: [
                    Icon(Icons.check_circle_outline,
                        size: 16, color: colors.onSurfaceVariant),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${group.toolName} · 已完成 $callCount 次调用',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: muted,
                      ),
                    ),
                    Icon(
                      _expanded ? Icons.expand_less : Icons.expand_more,
                      size: 18,
                      color: colors.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (_expanded)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 3, 0, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final msg in group.messages)
                  Padding(
                    key: ValueKey(msg.hashCode),
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: AiToolResultCard(
                      toolName: msg.toolName ?? group.toolName,
                      toolArgs: msg.toolArgs,
                      resultText: msg.type == AiChatMessageType.toolResult
                          ? msg.text
                          : null,
                      resultData: msg.type == AiChatMessageType.toolResult
                          ? msg.toolData
                          : null,
                      isResult: msg.type == AiChatMessageType.toolResult,
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

/// 工具调用参数的单行摘要：优先取第一个非空字符串值（如搜索关键词），
/// 没有字符串就退化成压平后的 JSON。
///
/// 112 号计划：从 `_ToolCardState` 提为文件级函数，让折叠行 [_ToolRunCard]
/// 与工具行 `AiToolResultCard` 共用同一套摘要口径（状态行只剩最后一步的样式）。
String _toolArgsSummary(Map<String, dynamic>? args) {
  if (args == null || args.isEmpty) return '准备调用';
  for (final value in args.values) {
    if (value is String && value.trim().isNotEmpty) return value.trim();
  }
  return _formatToolJson(args).replaceAll(RegExp(r'\s+'), ' ');
}

String _formatToolJson(Object? obj) {
  try {
    return const JsonEncoder.withIndent('  ').convert(obj ?? {});
  } catch (_) {
    return obj?.toString() ?? '';
  }
}

/// 112 号计划：一段工具 / 思考运行的折叠行。
///
/// 折叠态外观与 `AiToolResultCard` / `AiReasoningSection` 的提示行完全同构
/// （`Semantics(button, expanded)` + `SelectionContainer.disabled` + `InkWell` +
/// `Padding(h3,v7)` + `Row[icon16, gap8, Expanded(单行省略), chevron18]`），
/// 否则手机端 chevron 与工具行对不齐（P1 验收口径：距屏右 ≈11px）。
///
/// 折叠态文案 = 最后一步的样式 + ` · 共 N 步`：
/// * 最后一步是「只有思考」→ 心理图标 + `思考过程 · 共 N 步`；
/// * 最后一步是工具调用 / 结果 → 工具图标 + `'$toolName · $summary'` + ` · 共 N 步`。
/// 折叠态**不显示**「查看 N 条原始结果」入口（预期取舍，展开后每条工具行常显）。
class _ToolRunCard extends StatefulWidget {
  const _ToolRunCard({super.key, required this.run});

  final _ToolRun run;

  @override
  State<_ToolRunCard> createState() => _ToolRunCardState();
}

class _ToolRunCardState extends State<_ToolRunCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final muted =
        theme.textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant);
    final run = widget.run;
    final last = run.lastMessage;
    final lastIsReasoning = last.type == AiChatMessageType.assistant;
    final lastIsResult = last.type == AiChatMessageType.toolResult;
    final IconData icon;
    final String label;
    if (lastIsReasoning) {
      icon = Icons.psychology_outlined;
      label = '思考过程 · 共 ${run.stepCount} 步';
    } else {
      icon = lastIsResult
          ? Icons.check_circle_outline
          : Icons.build_outlined;
      final summary = lastIsResult
          ? (last.text.trim().isNotEmpty ? last.text.trim() : '已完成')
          : _toolArgsSummary(last.toolArgs);
      label = '${last.toolName ?? ''} · $summary · 共 ${run.stepCount} 步';
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          button: true,
          expanded: _expanded,
          child: SelectionContainer.disabled(
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => setState(() => _expanded = !_expanded),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 7),
                child: Row(
                  children: [
                    Icon(icon, size: 16, color: colors.onSurfaceVariant),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: muted,
                      ),
                    ),
                    Icon(
                      _expanded ? Icons.expand_less : Icons.expand_more,
                      size: 18,
                      color: colors.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        // 展开容器沿用 _ToolGroupCard / AiToolResultCard 的既有口径。
        if (_expanded)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 3, 0, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < run.messages.length; i++)
                  Padding(
                    // 成员身份用消息实例 + 序号，流式结束后同名同内容的重建
                    // 不会把展开态串到另一项上。
                    key: ValueKey(
                        'ai-tool-run-member-${run.messages[i].hashCode}-$i'),
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: _buildMember(run.messages[i]),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  /// 逐条还原 run 成员，复用现有卡片（各自仍可单独展开 / 收起）。
  Widget _buildMember(AiChatMessage msg) {
    if (msg.type == AiChatMessageType.assistant) {
      // run 折叠的前提是不含流式消息，因此这里一定是历史消息：streaming=false，
      // 且该消息没有正文（成员定义）→ hasContent=false，默认折叠，与
      // _MessageBubble 里历史思考块的自动状态一致。
      return AiReasoningSection(
        reasoningText: msg.reasoningText ?? '',
        streaming: false,
        hasContent: false,
      );
    }
    final isResult = msg.type == AiChatMessageType.toolResult;
    return AiToolResultCard(
      toolName: msg.toolName ?? '',
      toolArgs: msg.toolArgs,
      resultText: isResult ? msg.text : null,
      resultData: isResult ? msg.toolData : null,
      isResult: isResult,
    );
  }
}/// 工具调用/结果卡片
class AiToolResultCard extends StatefulWidget {
  const AiToolResultCard({
    super.key,
    required this.toolName,
    this.toolArgs,
    this.resultText,
    this.resultData,
    required this.isResult,
  });

  final String toolName;
  final Map<String, dynamic>? toolArgs;
  final String? resultText;
  final Object? resultData;
  final bool isResult;

  @override
  State<AiToolResultCard> createState() => _ToolCardState();
}

class _ToolCardState extends State<AiToolResultCard> {
  bool _expanded = false;

  bool _hasItems(Object? data) {
    return AiResultItem.decodeToolData(data).items.isNotEmpty;
  }

  int _itemCount(Object? data) {
    return AiResultItem.decodeToolData(data).items.length;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final muted =
        theme.textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant);
    // v8 `_ToolRow`：单行 `label · summary`，摘要单行省略，点整行展开详情。
    final summary = widget.isResult
        ? (widget.resultText?.trim().isNotEmpty == true
            ? widget.resultText!.trim()
            : '已完成')
        : _toolArgsSummary(widget.toolArgs);
    final hasItems = widget.isResult && _hasItems(widget.resultData);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: true,
          expanded: _expanded,
          child: SelectionContainer.disabled(
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => setState(() => _expanded = !_expanded),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 7),
                child: Row(
                  children: [
                    Icon(
                      widget.isResult
                          ? Icons.check_circle_outline
                          : Icons.build_outlined,
                      size: 16,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${widget.toolName} · $summary',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: muted,
                      ),
                    ),
                    Icon(
                      _expanded ? Icons.expand_less : Icons.expand_more,
                      size: 18,
                      color: colors.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        // 正式版既有功能：原始结果清单入口。改成提示行后仍默认可见，
        // 不塞进展开区（旧测试与用户习惯都依赖"一眼看到有几条"）。
        if (hasItems)
          Padding(
            padding: const EdgeInsets.only(left: 27),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () {
                  final items =
                      AiResultItem.decodeToolData(widget.resultData).items;
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => AiItemListPage(
                        title: '工具结果',
                        items: items,
                      ),
                    ),
                  );
                },
                icon: const Icon(Icons.list_alt_outlined, size: 14),
                label: Text('查看 ${_itemCount(widget.resultData)} 条原始结果'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ),
          ),
        if (_expanded)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 3, 0, 8),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: colors.surfaceContainerLow,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: colors.outlineVariant),
              ),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 完整结果文本（折叠时只在提示行里显示首行摘要）。
                    if (widget.isResult &&
                        (widget.resultText?.trim().isNotEmpty ?? false)) ...[
                      Text(widget.resultText!, style: muted),
                      const SizedBox(height: 8),
                    ],
                    // 原始参数/结果 JSON：保留正式版的原始数据查看能力。
                    Text(
                      _formatToolJson(widget.isResult
                          ? widget.resultData
                          : widget.toolArgs),
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: 'Consolas',
                        height: 1.55,
                        color: colors.onSurface,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// 结果清单入口卡片
class AiResultListEntryCard extends StatelessWidget {
  const AiResultListEntryCard({super.key, required this.message});

  final AiChatMessage message;

  @override
  Widget build(BuildContext context) {
    final report = AiResultItem.decodeToolData(message.toolData);
    final items = report.items;
    if (items.isEmpty) {
      final colorScheme = Theme.of(context).colorScheme;
      return Card(
        margin: const EdgeInsets.symmetric(vertical: 4),
        color: colorScheme.secondaryContainer,
        child: ListTile(
          leading:
              Icon(Icons.list_alt, color: colorScheme.onSecondaryContainer),
          title: const Text('清单结果暂不可读取'),
          subtitle: const Text('没有可展示的结果'),
          onTap: null,
        ),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _CompactResultCardRow(items: items),
        if (report.discardedCount > 0)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '${report.discardedCount} 条结果无法读取',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.error,
                  fontSize: 12,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// 结果卡片栏：带封面图的横向可滚动卡片栏，点击单卡进详情页，
/// 末尾"查看全部"入口进 [AiItemListPage] 全屏清单页。
/// 不论 [items] 条数多少均使用同一渲染路径，保持展示形态统一。
class _CompactResultCardRow extends StatelessWidget {
  const _CompactResultCardRow({required this.items});

  final List<AiResultItem> items;

  static const _cardWidth = 108.0;
  static const _coverHeight = 132.0;

  void _openDetail(BuildContext context, AiResultItem item) {
    Widget page;
    switch (item.source) {
      case aiSourcePicacg:
        page = PicacgComicPageV2(item.id);
      case aiSourceJm:
        page = JmComicPageV2(item.id);
      case aiSourceNhentai:
        page = NhentaiComicPageV2(item.id);
      case aiSourceEhentai:
        page = EhentaiComicPageV2(item.id);
      // 第十八轮新增源：不补这两支会走 default，点击会**静默跳回列表页**
      // 而不是详情页（无报错），表现为"点了详情却没进去"。
      case aiSourcePixiv:
        final session = PixivDetailSession(
          scope: PixivDetailScope.aiResults,
          entries: [
            for (final value in items)
              if (value.source == aiSourcePixiv &&
                  RegExp(r'^\d+$').hasMatch(value.id))
                PixivDetailEntry(
                  key: 'online:${value.id}',
                  comicId: value.id,
                  builder: (_) => PixivComicPageV2(value.id),
                ),
          ],
        );
        if (session.indexOf('online:${item.id}') < 0) {
          session.dispose();
          _openList(context);
          return;
        }
        openPixivDetailSession(context, session, 'online:${item.id}');
        return;
      case aiSourceKomiic:
        page = KomiicComicPageV2(item.id);
      default:
        // 127 号计划：JS 自定源结果直接进 `JsComicPage`（与清单页同一口径：
        // 按 jsKey 构造，源未注册也能落到带原因的 JS 入口页）。原先落到
        // `_openList` 对 JS 源同样打不开详情，只能停在占位 sheet。
        final jsKey = jsKeyOfSourceKey(item.source);
        if (jsKey == null) {
          _openList(context);
          return;
        }
        page = ComicSource.jsComicPageBuilderFor(jsKey)(
          aiResultItemToComic(item),
        );
    }
    Navigator.of(context).push(AppPageRoute(builder: (_) => page));
  }

  void _openList(BuildContext context) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => AiItemListPage(title: '工具结果', items: items),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      color: colorScheme.secondaryContainer,
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            height: _coverHeight + 48,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.all(8),
              itemCount: items.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (context, index) {
                final item = items[index];
                return _CompactResultCard(
                  item: item,
                  width: _cardWidth,
                  coverHeight: _coverHeight,
                  onTap: () => _openDetail(context, item),
                );
              },
            ),
          ),
          InkWell(
            onTap: () => _openList(context),
            child: Container(
              color: colorScheme.primaryContainer,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  Icon(Icons.list_alt,
                      size: 20, color: colorScheme.onPrimaryContainer),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '共 ${items.length} 条结果，查看全部',
                      style: TextStyle(
                        color: colorScheme.onPrimaryContainer,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  Icon(Icons.chevron_right,
                      color: colorScheme.onPrimaryContainer),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 卡片栏内单张卡片：封面图 + 限定行数标题。
class _CompactResultCard extends StatelessWidget {
  const _CompactResultCard({
    required this.item,
    required this.width,
    required this.coverHeight,
    required this.onTap,
  });

  final AiResultItem item;
  final double width;
  final double coverHeight;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: SizedBox(
        width: width,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child:
                  AiResultCover(item: item, width: width, height: coverHeight),
            ),
            const SizedBox(height: 4),
            Text(
              item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }
}

/// 下载确认卡片
class _DownloadConfirmCard extends StatelessWidget {
  const _DownloadConfirmCard({
    required this.pending,
    required this.onConfirm,
  });

  final PendingDownload pending;
  final void Function(bool) onConfirm;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final title = pending.title?.toString() ?? '未知漫画';
    final source = pending.source;
    // 127 号计划：JS 自定源显示源名（如「绅士漫画」），内置源沿用原 key。
    final sourceLabel = aiResultSourceLabel(source);
    final comicId = pending.comicId;

    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      color: colorScheme.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.download_outlined,
                  color: colorScheme.onTertiaryContainer,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '确认下载'.tl,
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: colorScheme.onTertiaryContainer,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '漫画：$title',
              style: TextStyle(color: colorScheme.onTertiaryContainer),
            ),
            Text(
              '来源：$sourceLabel，ID：$comicId',
              style: TextStyle(
                fontSize: 12,
                color: colorScheme.onTertiaryContainer.withValues(alpha: 0.7),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => onConfirm(false),
                  child: Text('取消'.tl),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: () => onConfirm(true),
                  child: Text('确认下载'.tl),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 侧栏右上角余额：加载中显示小转圈，unsupported 整块隐藏，error 红字。
/// 只做呈现，查询时机仍由 [_ConversationDrawerState.initState] 的
/// `AiBalanceClient.fetch()` 决定（每次打开查询一次，不在 rebuild 里重复查）。
class _BalanceLabel extends StatelessWidget {
  const _BalanceLabel({required this.future});

  final Future<AiBalanceResult>? future;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    // 字号 = 标题（bodyLarge，默认 16sp）的 2/3 ≈ 10.7sp。按主题基准算而非
    // 写死，避免用户调系统字号后比例失衡。
    final baseSize = theme.textTheme.bodyLarge?.fontSize ?? 16;
    final style = theme.textTheme.bodyLarge?.copyWith(
      fontSize: baseSize * 2 / 3,
      color: colorScheme.onSurfaceVariant,
    );
    return FutureBuilder<AiBalanceResult>(
      future: future,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return SizedBox(
            width: baseSize * 2 / 3,
            height: baseSize * 2 / 3,
            child: const CircularProgressIndicator(strokeWidth: 1.5),
          );
        }
        final result = snapshot.data;
        if (result == null || result.status == AiBalanceStatus.unsupported) {
          return const SizedBox.shrink();
        }
        if (result.status == AiBalanceStatus.error) {
          return Text(
            result.message ?? '余额获取失败',
            style: style?.copyWith(color: colorScheme.error),
          );
        }
        return Text(result.display, style: style);
      },
    );
  }
}

/// 会话侧栏（111 号计划 v8 外壳）。
///
/// 容器仍是 [Drawer]（保留语义与材质），但开合动画/遮罩由父级
/// `_drawerController` 自绘，所以不再依赖 Scaffold.drawer 的 Navigator.pop
/// 语义：关闭统一走 [onClose]（系统返回由父级登记在路由上的 LocalHistoryEntry
/// 接住，再回调 onClose 收起）。
class _ConversationDrawer extends StatefulWidget {
  /// v8：抽屉宽 min(312, 0.86×宽)，由父级 LayoutBuilder 算好后传入。
  final double width;
  final String? currentId;
  final Future<void> Function(AiConversationMeta) onSelect;
  final VoidCallback onNewConversation;
  final VoidCallback onClose;
  final void Function(String id, String newTitle) onRenamed;
  final Future<void> Function(String id) onDeleting;

  const _ConversationDrawer({
    required this.width,
    required this.currentId,
    required this.onSelect,
    required this.onNewConversation,
    required this.onClose,
    required this.onRenamed,
    required this.onDeleting,
  });

  @override
  State<_ConversationDrawer> createState() => _ConversationDrawerState();
}

class _ConversationDrawerState extends State<_ConversationDrawer> {
  Future<List<AiConversationMeta>>? _indexFuture;

  /// 15轮06号计划：当前 provider 的余额。侧栏关闭即销毁、打开才 inflate，
  /// 所以放 initState 天然满足“每次打开抽屉自动刷新”，不需要额外监听。
  Future<AiBalanceResult>? _balanceFuture;

  /// 111 号计划：搜索框只过滤当前真实索引列表，不写存储。
  final TextEditingController _searchController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _indexFuture = AiConversationStore.loadIndex();
    _balanceFuture = AiBalanceClient.fetch();
    // 41号计划：订阅注册表的 loading 广播，使某会话进入/退出后台 AI 处理时，
    // 侧栏对应行的 trailing 能够重新渲染，而不需要等待下一次手动 _refresh()。
    AiConversationRegistry.instance.addListener(_onRegistryChanged);
  }

  @override
  void dispose() {
    AiConversationRegistry.instance.removeListener(_onRegistryChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onRegistryChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _refresh() {
    setState(() {
      _indexFuture = AiConversationStore.loadIndex();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final searchBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(24),
      borderSide: BorderSide.none,
    );
    return Drawer(
      width: widget.width,
      backgroundColor: colors.surfaceContainerLow,
      elevation: 10,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Column(
            children: [
              SizedBox(
                height: 56,
                child: Row(
                  children: [
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'PicaKeep AI',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                    // 15轮06号计划：余额。位置按 v8 移到右上、关闭按钮左侧；
                    // 不支持余额查询的服务商整块隐藏（不占位、不报错）。
                    _BalanceLabel(future: _balanceFuture),
                    const SizedBox(width: 4),
                    IconButton(
                      tooltip: '关闭侧栏',
                      onPressed: widget.onClose,
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 4, bottom: 2),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _searchController,
                        style: theme.textTheme.bodyMedium,
                        textInputAction: TextInputAction.search,
                        decoration: InputDecoration(
                          hintText: '搜索对话',
                          prefixIcon: const Icon(Icons.search_rounded, size: 19),
                          filled: true,
                          fillColor: colors.surfaceContainerHigh,
                          border: searchBorder,
                          focusedBorder: searchBorder.copyWith(
                            borderSide: BorderSide(
                              color: colors.primary.withValues(alpha: .55),
                            ),
                          ),
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filledTonal(
                      style: IconButton.styleFrom(
                        fixedSize: const Size.square(48),
                      ),
                      tooltip: '新对话',
                      onPressed: () {
                        widget.onClose();
                        widget.onNewConversation();
                      },
                      icon: const Icon(Icons.add_rounded, size: 24),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: FutureBuilder<List<AiConversationMeta>>(
                  future: _indexFuture,
                  builder: (context, snapshot) {
                    if (!snapshot.hasData) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    final list = snapshot.data!;
                    return ValueListenableBuilder<TextEditingValue>(
                      valueListenable: _searchController,
                      builder: (context, value, _) {
                        final query = value.text.trim().toLowerCase();
                        final matches = <(int, AiConversationMeta)>[
                          for (var i = 0; i < list.length; i++)
                            if (query.isEmpty ||
                                list[i].title.toLowerCase().contains(query))
                              (i, list[i]),
                        ];
                        return ListView(
                          padding: EdgeInsets.zero,
                          children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(8, 18, 8, 6),
                              child: Text(
                                '最近对话',
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                            ),
                            if (list.isEmpty)
                              const ListTile(title: Text('暂无历史会话'))
                            else if (matches.isEmpty)
                              const ListTile(title: Text('没有匹配的对话'))
                            else
                              for (final entry in matches)
                                _conversationTile(entry.$2),
                          ],
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 真实会话条目：v8 的 leading 图标 + 单行标题 + trailing 时间；正式版
  /// 额外保留后台忙碌指示与三点菜单（重命名/删除）。
  Widget _conversationTile(AiConversationMeta meta) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isCurrent = meta.id == widget.currentId;
    final isLoading =
        AiConversationRegistry.instance.loadingIds.contains(meta.id);
    return ListTile(
      dense: true,
      // 用户真机反馈（2026-12-14）：三点菜单右侧空太多。ListTile 默认右边距 16，
      // 叠加 IconButton 的 padded 点击区（布局宽 48，24 图标左右各 12）→ 图标右缘
      // 距条目右缘 ≈28px。这里实测后把右边距收到 0（列表项右缘由 Drawer 外层 12
      // 内边距收口），图标右缘距条目右缘 ≈12px（改前 28px，右移 16px）。
      // 左侧保留 16 让 leading 图标不贴边。
      // 注意：不要缩小 IconButton 的 36×36 最小点击区（已经小于 44，再减会伤点击）；
      // 实测布局宽由 tapTargetSize 的 48 决定，缩 minimumSize 也不会改变布局宽。
      contentPadding: const EdgeInsets.only(left: 16, right: 0),
      leading: const Icon(Icons.chat_bubble_outline, size: 18),
      title: Text(meta.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      // 41号计划：该会话正在后台 loading 时，用转圈指示器替代三点菜单按钮；
      // 转圈态下不响应菜单点击（对正在写入的会话执行重命名/删除语义不明确）。
      trailing: isLoading
          ? const Padding(
              padding: EdgeInsets.all(8),
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(_formatTime(meta.updatedAt),
                    style: theme.textTheme.labelSmall),
                Builder(
                  builder: (buttonContext) => IconButton(
                    icon: const Icon(Icons.more_vert),
                    tooltip: '更多操作',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 36,
                      minHeight: 36,
                    ),
                    onPressed: () =>
                        _showConversationMenu(buttonContext, meta),
                  ),
                ),
              ],
            ),
      selected: isCurrent,
      selectedTileColor: colors.secondaryContainer,
      selectedColor: colors.onSecondaryContainer,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      onTap: () {
        if (isCurrent) return;
        widget.onClose();
        widget.onSelect(meta);
      },
    );
  }

  /// 三个点菜单：定位在按钮附近弹出，含"重命名"、"删除"两项。
  Future<void> _showConversationMenu(
      BuildContext context, AiConversationMeta meta) async {
    final buttonBox = context.findRenderObject() as RenderBox?;
    final overlayBox = Overlay.of(context, rootOverlay: true)
        .context
        .findRenderObject() as RenderBox?;
    RelativeRect position;
    if (buttonBox != null && overlayBox != null) {
      final topLeft =
          buttonBox.localToGlobal(Offset.zero, ancestor: overlayBox);
      final bottomRight = buttonBox.localToGlobal(
        buttonBox.size.bottomRight(Offset.zero),
        ancestor: overlayBox,
      );
      position = RelativeRect.fromRect(
        Rect.fromPoints(topLeft, bottomRight),
        Offset.zero & overlayBox.size,
      );
    } else {
      position = const RelativeRect.fromLTRB(0, 0, 0, 0);
    }

    final action = await showMenu<String>(
      context: context,
      position: position,
      useRootNavigator: true,
      items: const [
        PopupMenuItem(value: 'rename', child: Text('重命名')),
        PopupMenuItem(value: 'delete', child: Text('删除')),
      ],
    );
    if (!context.mounted) return;
    if (action == 'rename') {
      await _renameConversation(context, meta);
    } else if (action == 'delete') {
      await _confirmDelete(context, meta);
    }
  }

  /// 弹出输入框对话框重命名会话，确认后持久化并回调通知外层同步活跃 controller。
  Future<void> _renameConversation(
      BuildContext context, AiConversationMeta meta) async {
    final controller = TextEditingController(text: meta.title);
    final newTitle = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名会话'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 50,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (newTitle == null || newTitle.isEmpty) return;
    await AiConversationStore.renameConversation(meta.id, newTitle);
    widget.onRenamed(meta.id, newTitle);
    _refresh();
  }

  Future<void> _confirmDelete(
      BuildContext context, AiConversationMeta meta) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除会话'),
        content: Text('确定删除「${meta.title}」？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await widget.onDeleting(meta.id);
      await AiConversationStore.delete(meta.id);
      // onDeleting 已先切走并销毁当前/后台 controller，避免删除后晚写复建。
      if (mounted) {
        _refresh();
      }
    }
  }

  String _formatTime(DateTime time) {
    final now = DateTime.now();
    final diff = now.difference(time);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes}分钟前';
    if (diff.inHours < 24) return '${diff.inHours}小时前';
    if (diff.inDays < 30) return '${diff.inDays}天前';
    if (diff.inDays < 365) return '${(diff.inDays / 30).floor()}个月前';
    return '${time.year}-${time.month.toString().padLeft(2, '0')}-${time.day.toString().padLeft(2, '0')}';
  }
}

/// 111 号计划 v8：消息区右滑开栏的横向拖拽识别器（照 v8 `_DrawerOpenDrag`）。
///
/// 触摸右滑比 Flutter 选区的横拖稍早认领；等待长按时不提前抢占。命中链里存在
/// [_DrawerDragBoundary] 时按边界语义决定是否参与竞技：mouseOnly 边界只对鼠标
/// 让位（桌面拖选），触摸等指针仍参与；非 mouseOnly 边界（结果卡横滑区）对
/// 所有指针让位。
class _DrawerOpenDrag extends HorizontalDragGestureRecognizer {
  _DrawerOpenDrag()
      : super(supportedDevices: const {
          PointerDeviceKind.mouse,
          PointerDeviceKind.touch,
          PointerDeviceKind.stylus,
        }) {
    onlyAcceptDragOnThreshold = true;
  }

  Offset _movement = Offset.zero;

  @override
  bool isPointerAllowed(PointerEvent event) {
    if (!super.isPointerAllowed(event)) return false;
    final hit = HitTestResult();
    GestureBinding.instance.hitTestInView(hit, event.position, event.viewId);
    return !hit.path.any((entry) {
      final target = entry.target;
      // v8 语义：mouseOnly 边界只对鼠标让位（桌面在文字上拖选），触摸横拖仍
      // 交给开栏手势——否则手机从正文起手几乎无处右滑开侧栏。非 mouseOnly
      // 边界（结果卡 / 下载卡的横滑区）对所有指针让位。
      return target is _DrawerDragBoundary &&
          (!target.mouseOnly || event.kind == PointerDeviceKind.mouse);
    });
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    _movement = Offset.zero;
    super.addAllowedPointer(event);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerMoveEvent) _movement += event.delta;
    super.handleEvent(event);
  }

  @override
  bool hasSufficientGlobalDistanceToAccept(
      PointerDeviceKind kind, double? deviceTouchSlop) {
    final threshold = kind == PointerDeviceKind.mouse
        ? 8.0
        : math.min(12.0, (deviceTouchSlop ?? kTouchSlop) * 0.8);
    return _movement.dx >= threshold &&
        _movement.dx > _movement.dy.abs() * 1.35;
  }
}

/// 111 号计划 v8（M1）：短会话（消息不足一屏、列表完全不可滚动）时的竖向
/// 跟手兜底识别器。
///
/// 只在「列表不可滚动」时参与手势竞技：可滚动时 [isPointerAllowed] 直接返回
/// false，让位给列表自己的拖拽与 ScrollNotification 路径，绝不抢事件。
/// 为什么需要它见 `_messageListCannotScroll` 的注释（Flutter 的 canDrag 在
/// pending 落位后不会重算，竖向拖拽根本进不了手势竞技场）。
class _ChromeSwipeDrag extends VerticalDragGestureRecognizer {
  _ChromeSwipeDrag({required this.isEnabled})
      : super(supportedDevices: const {
          PointerDeviceKind.touch,
          PointerDeviceKind.stylus,
        }) {
    // 与列表拖拽一致：移动越过触摸 slop 才认领，避免轻微抖动抢走点击。
    onlyAcceptDragOnThreshold = true;
  }

  /// 当前是否允许该兜底手势参与竞技（读列表实时滚动能力）。
  final bool Function() isEnabled;

  @override
  bool isPointerAllowed(PointerEvent event) {
    if (!super.isPointerAllowed(event)) return false;
    return isEnabled();
  }
}

/// 标记正文选区 / 卡片横滑区域：按下时由开栏手势主动让出（v8 `_KeepContentDrag`）。
///
/// [mouseOnly] 为 true（正文 / 用户气泡 / 思考区等文字内容）：只有鼠标操作才
/// 让位，保证桌面拖选文字不被开栏手势截获；触摸横拖仍交给开栏手势，保证手机
/// 从正文右滑能打开侧栏（v8 `preview.dart:1192-1215` 同款语义）。
///
/// [mouseOnly] 为 false（结果卡 / 下载卡等横向滑动优先的内容区）：所有指针都
/// 让位，横滑手势始终归内容区。
class _KeepContentDrag extends SingleChildRenderObjectWidget {
  const _KeepContentDrag({required super.child, this.mouseOnly = false});

  final bool mouseOnly;

  @override
  _DrawerDragBoundary createRenderObject(BuildContext context) =>
      _DrawerDragBoundary(mouseOnly);

  @override
  void updateRenderObject(
      BuildContext context, _DrawerDragBoundary renderObject) {
    renderObject.mouseOnly = mouseOnly;
  }
}

class _DrawerDragBoundary extends RenderProxyBox {
  _DrawerDragBoundary(this.mouseOnly);

  bool mouseOnly;

  @override
  bool hitTestSelf(Offset position) => true;
}

/// 111 号计划 v8：AI 根页顶栏的小 Tab（参数与几何取自 preview.dart 的
/// `_CompactTabs`，preview.dart:1009-1080）。
///
/// 结构：底板 + 选中指示块 + 每格满宽的图标/点击层。
/// 旧实现每格用 `margin: all(6)` 从格子宽度里再扣 12px，窄屏（320 宽 5 个 Tab
/// 时每格只有 16）会把 19px 图标压成 4px 宽的扁片（M4，现有测试只断言「不溢出」
/// 所以是假绿）。现在图标固定 18/19 且用 [OverflowBox] 保留原尺寸——格子比
/// 图标窄时只允许相邻图标轻微重叠，绝不非等比压缩。
class _AiCompactTabs extends StatelessWidget {
  const _AiCompactTabs({
    required this.tabs,
    required this.activeIndex,
    required this.onTap,
  });

  final List<PaneItemEntry> tabs;
  final int activeIndex;
  final ValueChanged<int> onTap;

  /// 选中态图标 19、未选中 18（与预览 `_CompactTabs` 一致）。
  double _iconSize(int index) => index == activeIndex ? 19 : 18;

  @override
  Widget build(BuildContext context) {
    if (tabs.isEmpty) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final selected =
        activeIndex >= 0 && activeIndex < tabs.length ? activeIndex : -1;
    return SizedBox(
      height: 48,
      child: LayoutBuilder(builder: (context, c) {
        // 与预览一致：容器宽 = 每格宽 × 格数 + 8（左右各 4 内边距），每格上限 40。
        // 可用宽度不足时按实际宽度均分，不再用下限把「每格」和「图标」混在一起：
        // 图标尺寸固定，见下方 OverflowBox。
        final available = c.maxWidth - 8;
        if (available <= 0) return const SizedBox.shrink();
        final slot = (available / tabs.length).clamp(0.0, 40.0).toDouble();
        final width = math.min(c.maxWidth, slot * tabs.length + 8);
        final cell = (width - 8) / tabs.length;
        return SizedBox(
          width: width,
          height: 48,
          child: Stack(
            children: [
              // 底板：预览 `Positioned.fill(top: 6, bottom: 6)`。
              Positioned.fill(
                top: 6,
                bottom: 6,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(17),
                    border: Border.all(
                      color: scheme.outlineVariant.withValues(alpha: 0.75),
                    ),
                  ),
                ),
              ),
              // 选中指示块：宽 cell - 6、上下各 9，居中于选中格。start 与预览
              // `7 + index * slot` 同一几何（行内缩进 4，再让出指示块两侧各 3）。
              if (selected >= 0)
                AnimatedPositionedDirectional(
                  duration: const Duration(milliseconds: 180),
                  curve: Curves.easeOutCubic,
                  top: 9,
                  bottom: 9,
                  start: 7 + selected * cell,
                  width: math.max(0.0, cell - 6),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer,
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                ),
              // 每格满宽：点击区就是整格；图标用 OverflowBox 固定 18/19，
              // 窄屏下不被格子压缩。
              Positioned.fill(
                left: 4,
                right: 4,
                child: Row(
                  children: [
                    for (var i = 0; i < tabs.length; i++)
                      Expanded(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => onTap(i),
                          child: Center(
                            child: OverflowBox(
                              minWidth: _iconSize(i),
                              maxWidth: _iconSize(i),
                              minHeight: _iconSize(i),
                              maxHeight: _iconSize(i),
                              child: Icon(
                                i == selected
                                    ? tabs[i].activeIcon
                                    : tabs[i].icon,
                                size: _iconSize(i),
                                color: i == selected
                                    ? scheme.onPrimaryContainer
                                    : scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        );
      }),
    );
  }
}


/// 消息区顶部的浮动会话标题胶囊（111 号计划 v8）。
///
/// 视觉真源：`test/ui_preview/ai_chat/preview.dart` 的 `_ConversationTitle`——
/// 宽 58%、最小高 28、圆角 20、`surfaceContainerHigh` 底 + `outlineVariant`
/// α0.72 边框、横 12 竖 5 内边距、`labelMedium` + `onSurfaceVariant` 单行省略。
/// 本类只负责样式，显隐与数据由页面 State 控制（AnimatedOpacity + 字段）。
class _AiConversationTitle extends StatelessWidget {
  const _AiConversationTitle({super.key, required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return FractionallySizedBox(
      widthFactor: .58,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 28),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: colors.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(20),
            border:
                Border.all(color: colors.outlineVariant.withValues(alpha: .72)),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            child: Text(
              title,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelMedium
                  ?.copyWith(color: colors.onSurfaceVariant),
            ),
          ),
        ),
      ),
    );
  }
}

/// 输入区高度逐帧变化（800ms 过渡）时回调宿主，用于重新贴底。
///
/// 只对**高度**变化回调：加载态隐藏两侧图标时输入框宽度也会变，那不影响
/// 消息区视口高度，响应它反而会把懒加载列表的估算 maxScrollExtent 打乱。
class _ComposerResizeFollow extends SingleChildRenderObjectWidget {
  const _ComposerResizeFollow({
    required this.onHeightChanged,
    required super.child,
  });

  final VoidCallback onHeightChanged;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderComposerResizeFollow(onHeightChanged);

  @override
  void updateRenderObject(
      BuildContext context, _RenderComposerResizeFollow renderObject) {
    renderObject.onHeightChanged = onHeightChanged;
  }
}

class _RenderComposerResizeFollow extends RenderProxyBox {
  _RenderComposerResizeFollow(this.onHeightChanged);

  VoidCallback onHeightChanged;

  double? _lastHeight;

  @override
  void performLayout() {
    super.performLayout();
    final height = size.height;
    final last = _lastHeight;
    if (last != null && last != height) {
      onHeightChanged();
    }
    _lastHeight = height;
  }
}

/// 111 号计划 v8：输入区整行横滑切换相邻主 Tab（移植自
/// `test/ui_preview/ai_chat/preview.dart` 的 `_ComposerSwipe`）。
///
/// 只识别横向意图并回报换页方向：`delta < 0`（左滑）→ 右邻 Tab（+1），否则
/// 右滑 → 左邻 Tab（-1）。换页动作交给宿主（`AiMainNavBridge
/// .selectRelativeTab`），本层不持有导航状态。
///
/// [enabled] 为 false（取不到导航桥：独立预览 / 只挂 [AiChatPage] 的测试）时
/// 直接透传 [child]，不参与手势竞技，点按 / 聚焦 / 长按选字均保持原生语义。
class _AiComposerSwipe extends StatelessWidget {
  const _AiComposerSwipe({
    super.key,
    required this.onSwitchDelta,
    required this.child,
    this.enabled = true,
  });

  /// 换页方向回调：`1` = 切到右邻主 Tab，`-1` = 切到左邻主 Tab。
  final ValueChanged<int> onSwitchDelta;

  final Widget child;

  final bool enabled;

  @override
  Widget build(BuildContext context) {
    if (!enabled) return child;
    return RawGestureDetector(
      behavior: HitTestBehavior.opaque,
      gestures: {
        _AiComposerHorizontalDrag:
            GestureRecognizerFactoryWithHandlers<_AiComposerHorizontalDrag>(
          _AiComposerHorizontalDrag.new,
          (gesture) {
            var delta = 0.0;
            gesture.dragStartBehavior = DragStartBehavior.down;
            gesture.onStart = (_) => delta = 0;
            gesture.onUpdate = (details) => delta += details.delta.dx;
            gesture.onEnd = (details) {
              final speed = details.primaryVelocity ?? 0;
              // v8 阈值：够 52px，或 24px 起且速度方向与位移一致、够快
              // （420/s）。未达阈值不做任何事，避免短拖 / 回弹误触换页。
              if (delta.abs() < 52 &&
                  !(delta.abs() >= 24 &&
                      speed.abs() >= 420 &&
                      speed.sign == delta.sign)) {
                return;
              }
              onSwitchDelta(delta < 0 ? 1 : -1);
            };
          },
        ),
      },
      child: child,
    );
  }
}

/// 横向意图明确才参与切页：先于触摸选字拖动认领，但不抢点按或静止长按
/// （移植自 v8 `_ComposerHorizontalDrag`；与 [_DrawerOpenDrag] 的阈值同源）。
class _AiComposerHorizontalDrag extends HorizontalDragGestureRecognizer {
  Offset _movement = Offset.zero;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    _movement = Offset.zero;
    super.addAllowedPointer(event);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerMoveEvent) _movement += event.delta;
    super.handleEvent(event);
  }

  @override
  bool hasSufficientGlobalDistanceToAccept(
      PointerDeviceKind kind, double? deviceTouchSlop) {
    final dx = _movement.dx.abs();
    final threshold = kind == PointerDeviceKind.mouse
        ? 8.0
        : math.min(12.0, (deviceTouchSlop ?? kTouchSlop) * .8);
    return dx >= threshold && dx > _movement.dy.abs() * 1.35;
  }
}
