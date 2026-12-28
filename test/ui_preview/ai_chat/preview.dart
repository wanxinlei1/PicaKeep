// 问题：在不接入生产会话的情况下验证 AI 对话样式与交互。
// 方案：用内存样例实现独立页面，主题与外观入口由宿主提供。
// 验收：验证明暗主题、消息区跟手侧滑、工具展开和横向结果卡。

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:window_manager/window_manager.dart';

import 'preview_appearance.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final appearance = await PreviewAppearance.read();
  runApp(AiChatPreviewShell(
    appearance: appearance,
    readAppearance: PreviewAppearance.read,
    pageBuilder: (onAppearance) =>
        AiChatPreviewPage(onAppearance: onAppearance),
  ));
  if (Platform.isWindows) unawaited(_setPreviewWindowTitle());
}

Future<void> _setPreviewWindowTitle() async {
  await windowManager.ensureInitialized();
  await windowManager.setTitle('PicaKeep · AI 界面预览');
}

/// 独立 AI 预览页面，继承宿主主题，不负责读取或保存正式设置。
class AiChatPreviewPage extends StatefulWidget {
  const AiChatPreviewPage({super.key, required this.onAppearance});

  /// 用户打开「外观」时，把操作交给宿主。
  final VoidCallback onAppearance;

  @override
  State<AiChatPreviewPage> createState() => _AiChatPreviewPageState();
}

enum _Menu { search, tools, appearance, clear }

enum _PreviewTab {
  me('我', Icons.person_outline, Icons.person_rounded),
  ai('AI', Icons.smart_toy_outlined, Icons.smart_toy_rounded),
  favorites('收藏', Icons.local_activity_outlined, Icons.local_activity_rounded),
  explore('探索', Icons.explore_outlined, Icons.explore_rounded);

  const _PreviewTab(this.label, this.icon, this.selectedIcon);
  final String label;
  final IconData icon;
  final IconData selectedIcon;
}

class _AiChatPreviewPageState extends State<AiChatPreviewPage>
    with TickerProviderStateMixin {
  static const _barHeight = 56.0;
  late final _drawer = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
  );
  late final _bottomTabs = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 240),
    reverseDuration: const Duration(milliseconds: 1200),
  );
  final _searchFocus = FocusNode();
  final _menuFocus = FocusNode();
  final _draft = TextEditingController();
  final _search = TextEditingController();
  final _scroll = ScrollController();
  final _canJumpToLatest = ValueNotifier(false);
  final _showConversationTitle = ValueNotifier(true);
  double _chromeScrollDistance = 0;
  bool _pullingBottomTabs = false;
  bool _bottomTabsVisible = false;
  final _conversations = _sampleConversations();
  final _bookmarks = <_Message>{};
  final _messageAnchors = <_Message, GlobalKey>{};
  _PreviewTab _tab = _PreviewTab.ai;
  bool _sampleImage = false;
  int _selected = 0;
  bool _showTools = true;

  _Conversation get _current => _conversations[_selected];

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_updateJumpToLatest);
  }

  @override
  void dispose() {
    _drawer.dispose();
    _bottomTabs.dispose();
    _searchFocus.dispose();
    _menuFocus.dispose();
    _draft.dispose();
    _search.dispose();
    _scroll.dispose();
    _canJumpToLatest.dispose();
    _showConversationTitle.dispose();
    super.dispose();
  }

  Future<void> _openDrawer({bool search = false}) async {
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      await _drawer.animateTo(1, curve: Curves.easeOutCubic).orCancel;
    } on TickerCanceled {
      return;
    }
    if (mounted && search) _searchFocus.requestFocus();
  }

  Future<void> _closeDrawer() async {
    _searchFocus.unfocus();
    try {
      await _drawer.animateBack(0, curve: Curves.easeOutCubic).orCancel;
    } on TickerCanceled {
      return;
    }
    if (mounted && ModalRoute.of(context)?.isCurrent == true) {
      _menuFocus.requestFocus();
    }
  }

  void _settleDrawer({double velocity = 0, bool closing = false}) {
    // 按手势的起始状态选阈值，不要求收栏越过开栏的分界线。
    final snapOpenAt = closing ? 0.76 : 0.32;
    if (velocity > 420 || (velocity >= -420 && _drawer.value >= snapOpenAt)) {
      unawaited(_openDrawer());
    } else {
      _closeDrawer();
    }
  }

  void _select(int index) {
    if (_scroll.hasClients) _scroll.jumpTo(0);
    _draft.clear();
    _showConversationTitle.value = true;
    _chromeScrollDistance = 0;
    _setBottomTabsVisible(false);
    setState(() {
      _selected = index;
      _sampleImage = false;
      _messageAnchors.clear();
    });
    _closeDrawer();
  }

  void _newConversation() {
    _conversations.insert(0, _Conversation('新对话', '刚刚', []));
    _search.clear();
    _select(0);
  }

  void _send() {
    final text = _draft.text.trim();
    if (text.isEmpty && !_sampleImage) return;
    final message =
        _sampleImage ? (text.isEmpty ? '附上示例封面' : '$text\n附图：示例封面') : text;
    setState(() {
      if (_current.messages.isEmpty) _current.title = message.split('\n').first;
      _current.messages.addAll([
        _Message(message, user: true),
        const _Message('收到。我会先保留当前的候选结果，等你确认后再继续。', time: '刚刚'),
      ]);
      _sampleImage = false;
    });
    _draft.clear();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _jumpToLatest();
    });
  }

  void _switchTab(_PreviewTab tab) {
    if (tab == _tab) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _tab = tab);
    _chromeScrollDistance = 0;
    _pullingBottomTabs = false;
    if (tab == _PreviewTab.ai) _showConversationTitle.value = true;
    _setBottomTabsVisible(tab != _PreviewTab.ai);
  }

  void _updateJumpToLatest() {
    _canJumpToLatest.value =
        _scroll.hasClients && _scroll.position.extentAfter > 48;
  }

  void _setBottomTabsVisible(bool visible) {
    if (_bottomTabsVisible == visible &&
        (_bottomTabs.isAnimating || _bottomTabs.value == (visible ? 1 : 0))) {
      return;
    }
    _bottomTabsVisible = visible;
    if (visible) {
      _bottomTabs.animateTo(1, curve: Curves.easeOutCubic);
    } else {
      _bottomTabs.animateBack(
        0,
        duration: const Duration(milliseconds: 1200),
        curve: Curves.easeInOutCubic,
      );
    }
  }

  bool _onChatScroll(ScrollNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
      return false;
    }
    if (notification is ScrollStartNotification) {
      _chromeScrollDistance = 0;
    }
    if (notification is ScrollEndNotification) _finishBottomTabsPull();
    final delta = switch (notification) {
      ScrollUpdateNotification notification =>
        notification.dragDetails?.delta.dy,
      OverscrollNotification notification => notification.dragDetails?.delta.dy,
      _ => null,
    };
    if (delta != null) _applyChatSwipe(delta, followFinger: true);
    return false;
  }

  void _applyChatSwipe(double fingerDelta, {bool followFinger = false}) {
    if (_tab != _PreviewTab.ai || fingerDelta == 0) return;
    if (_chromeScrollDistance.sign != fingerDelta.sign) {
      _chromeScrollDistance = 0;
    }
    _chromeScrollDistance += fingerDelta;
    if (followFinger &&
        fingerDelta < 0 &&
        (_pullingBottomTabs || _chromeScrollDistance <= -8) &&
        !_bottomTabsVisible) {
      final distance =
          _pullingBottomTabs ? -fingerDelta : -_chromeScrollDistance;
      _pullingBottomTabs = true;
      _bottomTabs.value = (_bottomTabs.value + distance / 76).clamp(0.0, 1.0);
    } else if (followFinger && _pullingBottomTabs && fingerDelta > 0) {
      _bottomTabs.value =
          (_bottomTabs.value - fingerDelta / 76).clamp(0.0, 1.0);
    }
    if (_chromeScrollDistance.abs() < 18) return;
    final showTitle = _chromeScrollDistance > 0;
    _showConversationTitle.value = showTitle;
    if (!_pullingBottomTabs) _setBottomTabsVisible(!showTitle);
  }

  void _finishBottomTabsPull({bool canceled = false}) {
    if (!_pullingBottomTabs) return;
    _pullingBottomTabs = false;
    final visible = !canceled && _bottomTabs.value >= .24;
    _showConversationTitle.value = !visible;
    _setBottomTabsVisible(visible);
  }

  void _jumpToLatest() {
    if (!_scroll.hasClients) return;
    unawaited(_scroll.animateTo(
      _scroll.position.maxScrollExtent,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (_drawer.value > 0) _closeDrawer();
        },
      },
      child: Scaffold(
        bottomNavigationBar: AnimatedBuilder(
          animation: _bottomTabs,
          builder: (context, child) => _bottomTabs.isDismissed
              ? const SizedBox.shrink()
              // 收起时只裁掉已滑出屏幕的部分，仍露出的按钮可以点击。
              : ClipRect(
                  child: Align(
                  alignment: Alignment.topCenter,
                  heightFactor: _bottomTabs.value,
                  child: child,
                )),
          child: NavigationBar(
            height: 66,
            selectedIndex: _tab.index,
            onDestinationSelected: (i) => _switchTab(_PreviewTab.values[i]),
            destinations: [
              for (final tab in _PreviewTab.values)
                NavigationDestination(
                  icon: Icon(tab.icon),
                  selectedIcon: Icon(tab.selectedIcon),
                  label: tab.label,
                ),
            ],
          ),
        ),
        body: IndexedStack(
          index: _tab == _PreviewTab.ai ? 0 : 1,
          sizing: StackFit.expand,
          children: [
            ExcludeFocus(
                excluding: _tab != _PreviewTab.ai, child: _aiBody(colors)),
            SafeArea(child: _tabPlaceholder(colors)),
          ],
        ),
      ),
    );
  }

  Widget _tabPlaceholder(ColorScheme colors) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: _barHeight,
            alignment: AlignmentDirectional.centerStart,
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child:
                Text(_tab.label, style: Theme.of(context).textTheme.titleLarge),
          ),
          const Divider(height: 1),
          Expanded(
              child: Center(
                  child: Icon(_tab.icon, size: 36, color: colors.outline))),
        ],
      );

  Widget _aiBody(ColorScheme colors) => SafeArea(
        child: LayoutBuilder(builder: (context, bounds) {
          final width = math.min(312.0, bounds.maxWidth * 0.86);
          return AnimatedBuilder(
            animation: _drawer,
            child: _chat(width),
            builder: (context, chat) {
              final reveal = _drawer.value;
              return Stack(children: [
                Positioned.fill(
                    child: ExcludeFocus(excluding: reveal == 1, child: chat!)),
                if (reveal > 0) ...[
                  Positioned(
                    top: 0,
                    bottom: 0,
                    left: width * reveal,
                    right: 0,
                    child: _dragArea(width,
                        scrim: ColoredBox(
                          color: colors.scrim.withValues(alpha: 0.42 * reveal),
                        )),
                  ),
                  Positioned(
                    top: 0,
                    bottom: 0,
                    left: width * (reveal - 1),
                    width: width,
                    child: FocusScope(
                      autofocus: true,
                      child: _dragArea(width, child: _sidebar()),
                    ),
                  ),
                ],
              ]);
            },
          );
        }),
      );

  void _updateDrawer(double width, DragUpdateDetails details) {
    if (width > 0) {
      _drawer.value =
          (_drawer.value + details.delta.dx / width).clamp(0.0, 1.0);
    }
  }

  Widget _dragArea(double width, {Widget? scrim, Widget? child}) =>
      GestureDetector(
        behavior: HitTestBehavior.opaque,
        supportedDevices: const {
          PointerDeviceKind.mouse,
          PointerDeviceKind.touch,
          PointerDeviceKind.stylus,
          PointerDeviceKind.trackpad
        },
        dragStartBehavior: DragStartBehavior.down,
        onHorizontalDragStart: (_) => _drawer.stop(),
        onHorizontalDragUpdate: (details) => _updateDrawer(width, details),
        onHorizontalDragEnd: (details) => _settleDrawer(
          velocity: details.primaryVelocity ?? 0,
          closing: true,
        ),
        onHorizontalDragCancel: () => _settleDrawer(closing: true),
        onTap: scrim == null ? null : _closeDrawer,
        child: scrim ?? child,
      );

  Widget _swipeToOpen(double width, Widget child) => RawGestureDetector(
        behavior: HitTestBehavior.opaque,
        gestures: {
          _DrawerOpenDrag:
              GestureRecognizerFactoryWithHandlers<_DrawerOpenDrag>(
            _DrawerOpenDrag.new,
            (gesture) {
              gesture.dragStartBehavior = DragStartBehavior.down;
              gesture.onStart = (_) => _drawer.stop();
              gesture.onUpdate = (details) => _updateDrawer(width, details);
              gesture.onEnd = (details) =>
                  _settleDrawer(velocity: details.primaryVelocity ?? 0);
              gesture.onCancel = () {
                if (_drawer.value > 0 && !_drawer.isAnimating) {
                  _settleDrawer();
                }
              };
            },
          ),
        },
        child: child,
      );

  Widget _chat(double drawerWidth) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Column(children: [
      SizedBox(
        height: _barHeight,
        child: LayoutBuilder(
            builder: (context, bounds) => Row(children: [
                  IconButton(
                    style: IconButton.styleFrom(
                      minimumSize: const Size(44, 48),
                      maximumSize: const Size(44, 48),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    constraints:
                        const BoxConstraints.tightFor(width: 44, height: 48),
                    focusNode: _menuFocus,
                    tooltip: '打开侧栏',
                    icon: const Icon(Icons.menu_rounded),
                    onPressed: _openDrawer,
                  ),
                  _CompactTabs(
                    selected: _tab,
                    onSelected: _switchTab,
                    slot: ((bounds.maxWidth - 188) / 4).clamp(20.0, 40.0),
                  ),
                  const Spacer(),
                  IconButton(
                    style: IconButton.styleFrom(
                      minimumSize: const Size(44, 48),
                      maximumSize: const Size(44, 48),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    constraints:
                        const BoxConstraints.tightFor(width: 44, height: 48),
                    tooltip: '在线搜索',
                    icon: const Icon(Icons.travel_explore, size: 22),
                    onPressed: () => _previewSearch(online: true),
                  ),
                  IconButton(
                    style: IconButton.styleFrom(
                      minimumSize: const Size(44, 48),
                      maximumSize: const Size(44, 48),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    constraints:
                        const BoxConstraints.tightFor(width: 44, height: 48),
                    tooltip: '搜索',
                    icon: const Icon(Icons.search, size: 22),
                    onPressed: _previewSearch,
                  ),
                  SizedBox(
                      width: 44,
                      child: PopupMenuButton<_Menu>(
                        tooltip: '设置',
                        icon: const Icon(Icons.settings_outlined, size: 22),
                        padding: const EdgeInsets.all(10),
                        onSelected: (item) {
                          switch (item) {
                            case _Menu.search:
                              unawaited(_openDrawer(search: true));
                            case _Menu.tools:
                              unawaited(_tools());
                            case _Menu.appearance:
                              widget.onAppearance();
                            case _Menu.clear:
                              unawaited(_clearConversation());
                          }
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(
                              value: _Menu.search, child: Text('搜索对话')),
                          PopupMenuItem(value: _Menu.tools, child: Text('工具')),
                          PopupMenuItem(
                              value: _Menu.appearance, child: Text('外观')),
                          PopupMenuItem(
                              value: _Menu.clear, child: Text('清空对话…')),
                        ],
                      )),
                  const SizedBox(width: 4),
                ])),
      ),
      const Divider(height: 1),
      Expanded(
          child: Stack(children: [
        Positioned.fill(
            child: Listener(
                onPointerUp: (_) => _finishBottomTabsPull(),
                onPointerCancel: (_) => _finishBottomTabsPull(canceled: true),
                onPointerSignal: (event) {
                  if (event is PointerScrollEvent &&
                      event.scrollDelta.dy.abs() > event.scrollDelta.dx.abs()) {
                    _chromeScrollDistance = 0;
                    _applyChatSwipe(-event.scrollDelta.dy);
                  }
                },
                child: NotificationListener<ScrollNotification>(
                    onNotification: _onChatScroll,
                    child: _swipeToOpen(
                        drawerWidth,
                        _current.messages.isEmpty
                            ? LayoutBuilder(
                                builder: (context, bounds) =>
                                    SingleChildScrollView(
                                      dragStartBehavior: DragStartBehavior.down,
                                      physics:
                                          const AlwaysScrollableScrollPhysics(),
                                      child: SizedBox(
                                          height: bounds.maxHeight,
                                          child: Center(
                                            child: Icon(
                                                Icons.chat_bubble_outline,
                                                size: 34,
                                                color: colors.outline),
                                          )),
                                    ))
                            : NotificationListener<ScrollMetricsNotification>(
                                onNotification: (notification) {
                                  if (notification.depth == 0) {
                                    _updateJumpToLatest();
                                  }
                                  return false;
                                },
                                child: SingleChildScrollView(
                                    key: ValueKey(_current),
                                    dragStartBehavior: DragStartBehavior.down,
                                    physics:
                                        const AlwaysScrollableScrollPhysics(),
                                    controller: _scroll,
                                    padding: const EdgeInsets.only(
                                        top: 46, bottom: 4),
                                    // 样例会话很短，保留全部定位锚点；正式长列表不采用此实现。
                                    child: Column(
                                      children: [
                                        for (final message in _current.messages)
                                          _ChatWidth(
                                            key: _messageAnchors.putIfAbsent(
                                                message, GlobalKey.new),
                                            child: Padding(
                                              padding: const EdgeInsets.only(
                                                  bottom: 20),
                                              child: _MessageView(
                                                message: message,
                                                showTools: _showTools,
                                                bookmarked: _bookmarks
                                                    .contains(message),
                                                onBookmark: () => setState(() {
                                                  if (!_bookmarks
                                                      .remove(message)) {
                                                    _bookmarks.add(message);
                                                  }
                                                }),
                                              ),
                                            ),
                                          ),
                                      ],
                                    ))))))),
        Positioned.fill(
          top: 6,
          child: Align(
            alignment: Alignment.topCenter,
            child: IgnorePointer(
              child: ValueListenableBuilder<bool>(
                valueListenable: _showConversationTitle,
                builder: (context, visible, child) => ExcludeSemantics(
                  excluding: !visible,
                  child: AnimatedOpacity(
                    opacity: visible ? 1 : 0,
                    duration: const Duration(milliseconds: 150),
                    child: child,
                  ),
                ),
                child: _ConversationTitle(title: _current.title),
              ),
            ),
          ),
        ),
        if (_current.messages.isNotEmpty)
          PositionedDirectional(
            end: 0,
            top: 0,
            bottom: 0,
            child: Center(
                child: IconButton(
              tooltip: '定位消息',
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 28, height: 48),
              icon: const Icon(Icons.segment_rounded, size: 18),
              color: colors.onSurfaceVariant,
              onPressed: _locateMessage,
            )),
          ),
        PositionedDirectional(
          end: 16,
          bottom: 8,
          child: ValueListenableBuilder<bool>(
            valueListenable: _canJumpToLatest,
            builder: (context, visible, _) =>
                visible && _current.messages.isNotEmpty
                    ? IconButton.filledTonal(
                        tooltip: '滚到最新消息',
                        onPressed: _jumpToLatest,
                        icon: const Icon(Icons.vertical_align_bottom_rounded,
                            size: 20),
                      )
                    : const SizedBox.shrink(),
          ),
        ),
      ])),
      _ComposerSwipe(
          onSwipe: (delta) =>
              _switchTab(delta < 0 ? _PreviewTab.favorites : _PreviewTab.me),
          child: _ChatWidth(
              child: Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 14),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: colors.surfaceContainer,
                border: Border.all(color: colors.outlineVariant),
                borderRadius: BorderRadius.circular(18),
              ),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                if (_sampleImage)
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Padding(
                      padding: const EdgeInsetsDirectional.only(start: 10),
                      child: InputChip(
                        label: const Text('示例封面'),
                        avatar: const Icon(Icons.image_outlined, size: 16),
                        onDeleted: () => setState(() => _sampleImage = false),
                      ),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 4, 8, 4),
                  child: Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        IconButton(
                          tooltip: '提示词标签',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.tag_rounded, size: 20),
                          onPressed: _pickPrompt,
                        ),
                        IconButton(
                          tooltip: '发送图片',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.image_outlined, size: 20),
                          onPressed: _pickSampleImage,
                        ),
                        Expanded(
                            child: TextField(
                          controller: _draft,
                          textInputAction: TextInputAction.send,
                          minLines: 1,
                          maxLines: 3,
                          onSubmitted: (_) => _send(),
                          decoration: const InputDecoration(
                              hintText: '发送消息', border: InputBorder.none),
                        )),
                        ValueListenableBuilder<TextEditingValue>(
                          valueListenable: _draft,
                          builder: (context, value, _) => IconButton.filled(
                            tooltip: '发送',
                            onPressed:
                                value.text.trim().isEmpty && !_sampleImage
                                    ? null
                                    : _send,
                            icon: const Icon(Icons.arrow_upward_rounded),
                          ),
                        ),
                      ]),
                ),
              ]),
            ),
          ))),
    ]);
  }

  Future<void> _previewSearch({bool online = false}) async {
    var query = '';
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(builder: (context, setDialogState) {
        final results = query.isEmpty
            ? const <_Result>[]
            : _conversations
                .expand((conversation) => conversation.messages)
                .expand((message) => message.results)
                .where((result) => result.title.toLowerCase().contains(query))
                .toList();
        return AlertDialog(
          title: Text(online ? '在线搜索 · 样例' : '搜索 · 样例'),
          content: SizedBox(
              width: 360,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                TextField(
                  onChanged: (value) =>
                      setDialogState(() => query = value.trim().toLowerCase()),
                  decoration: const InputDecoration(
                      hintText: '搜索样例作品', prefixIcon: Icon(Icons.search)),
                ),
                if (query.isNotEmpty)
                  for (final result in results.take(3))
                    ListTile(title: Text(result.title)),
                if (query.isNotEmpty && results.isEmpty)
                  const Padding(
                      padding: EdgeInsets.only(top: 16),
                      child: Text('没有匹配的样例')),
              ])),
          scrollable: true,
        );
      }),
    );
  }

  Future<void> _pickPrompt() async {
    final prompt = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      builder: (context) => SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
        for (final prompt in ['仅查本地收藏', '按封面匹配', '整理收藏'])
          ListTile(
              leading: const Icon(Icons.tag),
              title: Text(prompt),
              onTap: () => Navigator.pop(context, prompt)),
      ])),
    );
    if (!mounted || prompt == null) return;
    final text = _draft.text.isEmpty ? '#$prompt ' : '${_draft.text} #$prompt ';
    _draft.value = TextEditingValue(
        text: text, selection: TextSelection.collapsed(offset: text.length));
  }

  Future<void> _pickSampleImage() async {
    final added = await showModalBottomSheet<bool>(
      context: context,
      useSafeArea: true,
      builder: (context) => SafeArea(
          child: ListTile(
        leading: const Icon(Icons.image_outlined),
        title: const Text('添加示例封面'),
        onTap: () => Navigator.pop(context, true),
      )),
    );
    if (mounted && added == true) setState(() => _sampleImage = true);
  }

  Future<void> _locateMessage() async {
    final messages = _current.messages;
    final target = await showModalBottomSheet<_Message>(
      context: context,
      useSafeArea: true,
      builder: (context) => SafeArea(
          child: ListView.builder(
        shrinkWrap: true,
        itemCount: messages.length,
        itemBuilder: (context, index) {
          final message = messages[index];
          return ListTile(
            leading: Icon(
                message.user ? Icons.person_outline : Icons.smart_toy_outlined),
            title: Text(message.text,
                maxLines: 1, overflow: TextOverflow.ellipsis),
            onTap: () => Navigator.pop(context, message),
          );
        },
      )),
    );
    final anchor =
        target == null ? null : _messageAnchors[target]?.currentContext;
    if (!mounted || anchor == null) return;
    await Scrollable.ensureVisible(anchor,
        duration: const Duration(milliseconds: 220));
  }

  Future<void> _clearConversation() async {
    final clear = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
              title: const Text('清空预览对话？'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: const Text('取消')),
                TextButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('清空')),
              ],
            ));
    if (!mounted || clear != true) return;
    setState(() {
      _bookmarks.removeAll(_current.messages);
      _current.messages.clear();
      _messageAnchors.clear();
      _canJumpToLatest.value = false;
    });
  }

  Widget _sidebar() {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final searchBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(24),
      borderSide: BorderSide.none,
    );
    return Material(
      color: colors.surfaceContainerLow,
      elevation: 10,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Column(children: [
          SizedBox(
              height: _barHeight,
              child: Row(children: [
                const SizedBox(width: 8),
                Expanded(
                    child: Text('PicaKeep AI',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium)),
                Tooltip(
                  message: '示例余额',
                  child: Text('¥15.80',
                      style: theme.textTheme.labelLarge
                          ?.copyWith(color: colors.onSurfaceVariant)),
                ),
                const SizedBox(width: 4),
                IconButton(
                    tooltip: '关闭侧栏',
                    onPressed: _closeDrawer,
                    icon: const Icon(Icons.close)),
              ])),
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 2),
            child: Row(children: [
              Expanded(
                child: TextField(
                  controller: _search,
                  focusNode: _searchFocus,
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
                          color: colors.primary.withValues(alpha: .55)),
                    ),
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filledTonal(
                style: IconButton.styleFrom(fixedSize: const Size.square(48)),
                tooltip: '新对话',
                onPressed: _newConversation,
                icon: const Icon(Icons.add_rounded, size: 24),
              ),
            ]),
          ),
          Expanded(
              child: ListView(padding: EdgeInsets.zero, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 18, 8, 6),
              child: Text('最近对话',
                  style: theme.textTheme.labelMedium
                      ?.copyWith(color: colors.onSurfaceVariant)),
            ),
            ValueListenableBuilder<TextEditingValue>(
              valueListenable: _search,
              builder: (context, value, _) {
                final query = value.text.trim().toLowerCase();
                final matches = _conversations
                    .asMap()
                    .entries
                    .where((entry) =>
                        entry.value.title.toLowerCase().contains(query))
                    .toList();
                return Column(children: [
                  if (matches.isEmpty) const ListTile(title: Text('没有匹配的对话')),
                  for (final entry in matches)
                    ListTile(
                      leading: const Icon(Icons.chat_bubble_outline, size: 18),
                      title: Text(entry.value.title,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      trailing: Text(entry.value.time,
                          style: theme.textTheme.labelSmall),
                      dense: true,
                      selected: _selected == entry.key,
                      selectedTileColor: colors.secondaryContainer,
                      selectedColor: colors.onSecondaryContainer,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8)),
                      onTap: () => _select(entry.key),
                    ),
                ]);
              },
            ),
          ])),
          const Divider(height: 1),
          Row(children: [
            IconButton(
                tooltip: '工具',
                icon: const Icon(Icons.build_outlined),
                onPressed: _tools),
            IconButton(
                tooltip: '外观设置',
                icon: const Icon(Icons.settings_outlined),
                onPressed: () {
                  _closeDrawer();
                  widget.onAppearance();
                }),
          ]),
        ]),
      ),
    );
  }

  Future<void> _tools() async {
    if (_drawer.value > 0) _closeDrawer();
    final visible = await showDialog<bool>(
        context: context,
        builder: (context) => SimpleDialog(
              title: const Text('工具'),
              children: [
                SwitchListTile(
                  title: const Text('显示工具轨迹'),
                  value: _showTools,
                  onChanged: (value) => Navigator.pop(context, value),
                )
              ],
            ));
    if (mounted && visible != null) setState(() => _showTools = visible);
  }
}

class _ConversationTitle extends StatelessWidget {
  const _ConversationTitle({required this.title});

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

class _CompactTabs extends StatelessWidget {
  const _CompactTabs(
      {required this.selected, required this.onSelected, required this.slot});

  final _PreviewTab selected;
  final ValueChanged<_PreviewTab> onSelected;
  final double slot;
  static const _radius = 17.0;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SizedBox(
      width: slot * _PreviewTab.values.length + 8,
      height: 48,
      child: Stack(children: [
        Positioned.fill(
          top: 6,
          bottom: 6,
          child: DecoratedBox(
              decoration: BoxDecoration(
            color: colors.surfaceContainerLow,
            borderRadius: BorderRadius.circular(_radius),
            border:
                Border.all(color: colors.outlineVariant.withValues(alpha: .75)),
          )),
        ),
        AnimatedPositionedDirectional(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          top: 9,
          bottom: 9,
          start: 7 + selected.index * slot,
          width: slot - 6,
          child: DecoratedBox(
              decoration: BoxDecoration(
            color: colors.primaryContainer,
            borderRadius: BorderRadius.circular(14),
          )),
        ),
        Positioned.fill(
          left: 4,
          right: 4,
          child: Material(
            type: MaterialType.transparency,
            child: Row(children: [
              for (final tab in _PreviewTab.values)
                SizedBox(
                    width: slot,
                    height: double.infinity,
                    child: Semantics(
                      selected: selected == tab,
                      child: Tooltip(
                          message: '切换到${tab.label}',
                          child: InkWell(
                            borderRadius: BorderRadius.circular(_radius),
                            onTap: () => onSelected(tab),
                            child: Icon(
                                selected == tab ? tab.selectedIcon : tab.icon,
                                size: selected == tab ? 19 : 18,
                                color: selected == tab
                                    ? colors.onPrimaryContainer
                                    : colors.onSurfaceVariant),
                          )),
                    )),
            ]),
          ),
        ),
      ]),
    );
  }
}

class _ComposerSwipe extends StatelessWidget {
  const _ComposerSwipe({required this.onSwipe, required this.child});

  final ValueChanged<double> onSwipe;
  final Widget child;

  @override
  Widget build(BuildContext context) => RawGestureDetector(
        behavior: HitTestBehavior.opaque,
        gestures: {
          _ComposerHorizontalDrag:
              GestureRecognizerFactoryWithHandlers<_ComposerHorizontalDrag>(
            _ComposerHorizontalDrag.new,
            (gesture) {
              var delta = 0.0;
              gesture.dragStartBehavior = DragStartBehavior.down;
              gesture.onStart = (_) => delta = 0;
              gesture.onUpdate = (details) => delta += details.delta.dx;
              gesture.onEnd = (details) {
                final speed = details.primaryVelocity ?? 0;
                if (delta.abs() >= 52 ||
                    (delta.abs() >= 24 &&
                        speed.abs() >= 420 &&
                        speed.sign == delta.sign)) {
                  onSwipe(delta);
                }
              };
            },
          ),
        },
        child: child,
      );
}

/// 横向意图明确才参与切页，先于触摸选字拖动，但不抢点按或静止长按。
class _ComposerHorizontalDrag extends HorizontalDragGestureRecognizer {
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

/// 触摸右滑比 Flutter 选区的横拖稍早认领；等待长按时不提前抢占。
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

/// 标记横滑内容或桌面选字区域，按下时由开栏手势主动让出。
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

class _ChatWidth extends StatelessWidget {
  const _ChatWidth({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, bounds) => Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 880),
            child: Padding(
              padding: EdgeInsets.symmetric(
                  horizontal: bounds.maxWidth < 600 ? 16 : 28),
              child: SizedBox(width: double.infinity, child: child),
            ),
          ),
        ),
      );
}

class _Conversation {
  _Conversation(this.title, this.time, this.messages);
  String title;
  final String time;
  final List<_Message> messages;
}

class _Message {
  const _Message(this.text,
      {this.user = false,
      this.tools = const [],
      this.results = const [],
      this.time});
  final String text;
  final bool user;
  final List<_ToolStep> tools;
  final List<_Result> results;
  final String? time;
}

class _MessageView extends StatelessWidget {
  const _MessageView({
    required this.message,
    required this.showTools,
    required this.bookmarked,
    required this.onBookmark,
  });
  final _Message message;
  final bool showTools;
  final bool bookmarked;
  final VoidCallback onBookmark;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    if (message.user) {
      return LayoutBuilder(
          builder: (context, bounds) => Align(
                alignment: Alignment.centerRight,
                child: _KeepContentDrag(
                    mouseOnly: true,
                    child: Container(
                      constraints:
                          BoxConstraints(maxWidth: bounds.maxWidth * 0.7),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: colors.primaryContainer,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: SelectionArea(
                        child: Text(message.text,
                            style: TextStyle(color: colors.onPrimaryContainer)),
                      ),
                    )),
              ));
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (showTools && message.tools.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Column(children: [
            for (final step in message.tools) _ToolRow(step: step),
          ]),
        ),
      // 不在列表外包选区，否则 Windows 鼠标从回复下方空白起手也会被选区抢走。
      _KeepContentDrag(
          mouseOnly: true,
          child: SelectionArea(child: _AssistantMarkdown(data: message.text))),
      if (message.results.isNotEmpty) ...[
        const SizedBox(height: 10),
        _KeepContentDrag(
            child: SelectionContainer.disabled(
                child: _ResultStrip(items: message.results))),
      ],
      SelectionContainer.disabled(
        child: Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
            IconButton(
              tooltip: '复制回复',
              visualDensity: VisualDensity.compact,
              icon: Icon(Icons.copy_outlined,
                  size: 17, color: colors.onSurfaceVariant),
              onPressed: () => _copy(context, message.text),
            ),
            IconButton(
              tooltip: bookmarked ? '取消标记' : '标记回复',
              visualDensity: VisualDensity.compact,
              isSelected: bookmarked,
              icon: Icon(Icons.bookmark_border,
                  size: 18, color: colors.onSurfaceVariant),
              selectedIcon:
                  Icon(Icons.bookmark, size: 18, color: colors.primary),
              onPressed: onBookmark,
            ),
            if (message.time != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text(message.time!,
                    style: theme.textTheme.labelSmall
                        ?.copyWith(color: colors.onSurfaceVariant)),
              ),
          ]),
        ),
      ),
    ]);
  }
}

class _AssistantMarkdown extends StatelessWidget {
  const _AssistantMarkdown({required this.data});

  final String data;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final base = theme.textTheme;
    final body =
        base.bodyLarge?.copyWith(color: colors.onSurface, height: 1.55);
    TextStyle? heading(TextStyle? style) =>
        style?.copyWith(color: colors.onSurface, fontWeight: FontWeight.w700);

    return MarkdownBody(
      data: data,
      fitContent: false,
      styleSheet: MarkdownStyleSheet.fromTheme(theme).copyWith(
        p: body,
        h2: heading(base.titleLarge),
        h3: heading(base.titleMedium),
        listBullet: body?.copyWith(color: colors.onSurfaceVariant),
        blockSpacing: 8,
        code: base.bodyMedium?.copyWith(
          fontFamily: 'monospace',
          color: colors.onSurface,
          backgroundColor: colors.surfaceContainerHigh,
        ),
        codeblockPadding: const EdgeInsets.all(12),
        codeblockDecoration: BoxDecoration(
          color: colors.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(8),
        ),
        tableHead: heading(base.bodyMedium),
        tableBody: base.bodyMedium?.copyWith(color: colors.onSurface),
        tableColumnWidth: const FlexColumnWidth(),
        tableCellsPadding:
            const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
        tableBorder: TableBorder(
          horizontalInside: BorderSide(color: colors.outlineVariant),
          bottom: BorderSide(color: colors.outlineVariant),
        ),
      ),
    );
  }
}

Future<void> _copy(BuildContext context, String text) async {
  await Clipboard.setData(ClipboardData(text: text));
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
        const SnackBar(content: Text('已复制'), duration: Duration(seconds: 1)));
}

enum _ToolKind {
  command(Icons.terminal_rounded, '运行命令'),
  file(Icons.description_outlined, '读取文件'),
  context(Icons.inventory_2_outlined, '上下文注入'),
  thinking(Icons.psychology_outlined, '思考');

  const _ToolKind(this.icon, this.label);
  final IconData icon;
  final String label;
}

class _ToolStep {
  const _ToolStep(this.kind, this.summary, this.detail, {this.command});
  final _ToolKind kind;
  final String summary;
  final String detail;
  final String? command;
}

class _ToolRow extends StatefulWidget {
  const _ToolRow({required this.step});
  final _ToolStep step;

  @override
  State<_ToolRow> createState() => _ToolRowState();
}

class _ToolRowState extends State<_ToolRow> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final step = widget.step;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final muted =
        theme.textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Semantics(
        button: true,
        expanded: _expanded,
        child: SelectionContainer.disabled(
            child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: () => setState(() => _expanded = !_expanded),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 7),
            child: Row(children: [
              Icon(step.kind.icon, size: 16, color: colors.onSurfaceVariant),
              const SizedBox(width: 8),
              Expanded(
                  child: Text('${step.kind.label} · ${step.summary}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: muted)),
              Icon(_expanded ? Icons.expand_less : Icons.expand_more,
                  size: 18, color: colors.onSurfaceVariant),
            ]),
          ),
        )),
      ),
      if (_expanded)
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 3, 0, 8),
          child: step.command == null
              ? Padding(
                  padding: const EdgeInsets.only(left: 20),
                  child: Text(step.detail, style: muted))
              : DecoratedBox(
                  decoration: BoxDecoration(
                    color: colors.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: colors.outlineVariant),
                  ),
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 2, 4, 2),
                          child: Row(children: [
                            Tooltip(
                              message: '已完成（模拟）',
                              child: Icon(Icons.circle,
                                  size: 8, color: colors.tertiary),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                                child: Text(step.command!,
                                    style: _codeStyle(theme))),
                            IconButton(
                                tooltip: '复制命令和输出',
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(Icons.copy, size: 16),
                                onPressed: () => _copy(context,
                                    '${step.command}\n${step.detail}')),
                          ]),
                        ),
                        const Divider(height: 1),
                        Padding(
                          padding: const EdgeInsets.all(12),
                          child: Text(step.detail, style: _codeStyle(theme)),
                        ),
                      ]),
                ),
        ),
    ]);
  }

  TextStyle? _codeStyle(ThemeData theme) => theme.textTheme.bodySmall?.copyWith(
        fontFamily: 'Consolas',
        height: 1.55,
        color: theme.colorScheme.onSurface,
      );
}

class _Result {
  const _Result(this.title, this.source, this.score, this.icon);
  final String title;
  final String source;
  final String score;
  final IconData icon;
}

class _ResultStrip extends StatelessWidget {
  const _ResultStrip({required this.items});
  final List<_Result> items;
  static const _coverWidth = 108.0;
  static const _coverHeight = 132.0;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final scrollBehavior = ScrollConfiguration.of(context);
    return SizedBox(
        width: double.infinity,
        child: Card(
          margin: const EdgeInsets.symmetric(vertical: 4),
          clipBehavior: Clip.antiAlias,
          color: colors.secondaryContainer,
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            SizedBox(
              height: _coverHeight + 52,
              child: ScrollConfiguration(
                behavior: scrollBehavior.copyWith(dragDevices: {
                  ...scrollBehavior.dragDevices,
                  PointerDeviceKind.mouse,
                }),
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.all(8),
                  itemCount: items.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 8),
                  itemBuilder: (context, index) {
                    final item = items[index];
                    return InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => _detail(context, item),
                      child: SizedBox(
                          width: _coverWidth,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SizedBox(
                                  height: _coverHeight,
                                  width: _coverWidth,
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: index.isEven
                                          ? colors.surfaceContainerHighest
                                          : colors.tertiaryContainer,
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: Icon(item.icon,
                                        size: 34,
                                        color: index.isEven
                                            ? colors.onSurfaceVariant
                                            : colors.onTertiaryContainer),
                                  )),
                              const SizedBox(height: 4),
                              Expanded(
                                  child: Text(item.title,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                          fontSize: 12,
                                          color: colors.onSecondaryContainer))),
                            ],
                          )),
                    );
                  },
                ),
              ),
            ),
            Material(
              color: colors.primaryContainer,
              child: InkWell(
                onTap: () => _allResults(context),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: Row(children: [
                    Icon(Icons.list_alt,
                        size: 20, color: colors.onPrimaryContainer),
                    const SizedBox(width: 6),
                    Expanded(
                        child: Text('共 ${items.length} 条结果，查看全部',
                            style: TextStyle(
                                color: colors.onPrimaryContainer,
                                fontWeight: FontWeight.bold))),
                    Icon(Icons.chevron_right, color: colors.onPrimaryContainer),
                  ]),
                ),
              ),
            ),
          ]),
        ));
  }

  void _allResults(BuildContext context) {
    showDialog<void>(
        context: context,
        builder: (context) => SimpleDialog(
              title: const Text('工具结果'),
              children: [
                for (final item in items)
                  ListTile(
                    leading: Icon(item.icon),
                    title: Text(item.title),
                    subtitle: Text('${item.source} · ${item.score}'),
                    onTap: () => _detail(context, item),
                  )
              ],
            ));
  }

  void _detail(BuildContext context, _Result item) {
    showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
              icon: Icon(item.icon),
              title: Text(item.title),
              content: Text('${item.source} · ${item.score}'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('关闭'))
              ],
            ));
  }
}

List<_Conversation> _sampleConversations() => [
      _Conversation('找相似作品', '14:32', [
        const _Message('帮我根据封面找相似作品，优先看本地收藏。', user: true),
        const _Message(
          '找到 **6 条候选**，前两条与封面构图最接近。第一条在本地收藏里，可以先核对封面；其余候选的匹配度较低。',
          time: '14:32',
          tools: [
            _ToolStep(_ToolKind.file, '读取示例封面', '附件：sample-cover.png\n来源：预览样例'),
            _ToolStep(_ToolKind.context, '本地收藏 · 封面索引',
                '检索范围：本地收藏与示例书库\n不访问真实文件或网络。'),
            _ToolStep(_ToolKind.command, '检索相似封面',
                '扫描 24 条示例索引\n返回 6 条候选\n最高相似度：47.1%',
                command: 'cover-search --sample --limit 6'),
            _ToolStep(_ToolKind.thinking, '按匹配度筛选候选', '先核对收藏中的高分候选，其余仅作参考。'),
          ],
          results: [
            _Result('夜行图书馆', '本地收藏', '47.1%', Icons.auto_stories_outlined),
            _Result('霜月回廊', '示例书库', '38.6%', Icons.nights_stay_outlined),
            _Result('海风来信', '示例书库', '25.6%', Icons.waves_outlined),
            _Result('群星邮局', '本地收藏', '23.4%', Icons.mail_outline),
            _Result('春日手稿', '示例书库', '21.8%', Icons.draw_outlined),
            _Result('雾中的车站', '示例书库', '20.3%', Icons.train_outlined),
          ],
        ),
      ]),
      _Conversation('收藏整理', '昨天', [
        const _Message('帮我整理最近加入的收藏。', user: true),
        const _Message('最近加入了 8 本作品，其中 3 本尚未分组。'),
      ]),
      _Conversation('阅读设置', '周一', [
        const _Message('保留连续滚动模式。', user: true),
        const _Message('已在这段对话里记下你的偏好。'),
      ]),
    ];
