import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/components.dart';
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/foundation/state_controller.dart';
import 'package:picakeep/pages/settings/settings_page.dart';

import 'plaza_account.dart';
import 'plaza_api.dart';
import 'plaza_detail.dart';
import 'plaza_drafts.dart';
import 'plaza_editor.dart';
import 'plaza_feed.dart';
import 'plaza_inbox.dart';
import 'plaza_preferences.dart';
import 'plaza_shared.dart';
import 'tokens.dart';
import 'widgets/plaza_drawer.dart';
import 'widgets/plaza_segmented_tabs.dart';
import 'widgets/publish_notes_sheet.dart';

/// 仅接受明确向右的水平滑动，避免抢占纵向列表滚动与点击。
class _DrawerOpenDrag extends HorizontalDragGestureRecognizer {
  _DrawerOpenDrag({super.debugOwner}) {
    onlyAcceptDragOnThreshold = true;
    dragStartBehavior = DragStartBehavior.down;
  }

  final _movements = <int, Offset>{};

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerDownEvent) {
      _movements[event.pointer] = Offset.zero;
    } else if (event is PointerMoveEvent) {
      final total = (_movements[event.pointer] ?? Offset.zero) + event.delta;
      _movements[event.pointer] = total;
      final slop = event.kind == PointerDeviceKind.mouse
          ? 8.0
          : math.min(12.0, (gestureSettings?.touchSlop ?? kTouchSlop) * 0.8);
      if (total.dx < 0 && total.dx.abs() >= slop) {
        resolvePointer(event.pointer, GestureDisposition.rejected);
        _movements.remove(event.pointer);
        return;
      }
      if (total.dy.abs() >= slop && total.dy.abs() > total.dx.abs() * 0.75) {
        resolvePointer(event.pointer, GestureDisposition.rejected);
        _movements.remove(event.pointer);
        return;
      }
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      _movements.remove(event.pointer);
    }
    super.handleEvent(event);
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _movements.remove(pointer);
    super.didStopTrackingLastPointer(pointer);
  }
}

class PlazaPage extends StatefulWidget {
  const PlazaPage({super.key});
  @override
  State<PlazaPage> createState() => _PlazaState();
}

class _PlazaState extends State<PlazaPage> with SingleTickerProviderStateMixin {
  final api = PlazaApi.instance;
  String tier = 'all_age';
  final _shelves = <String, PlazaShelfState>{};
  String get activeTier => plazaAdultEnabled ? tier : 'all_age';
  int unread = 0, pendingReports = 0;
  String? account;

  late final AnimationController _drawerController;
  OverlayEntry? _drawerOverlay;
  LocalHistoryEntry? _drawerHistory;
  AiMainNavBridge? _bridge;
  bool _drawerOpen = false;
  double _drawerWidth = 312;

  @override
  void initState() {
    super.initState();
    _drawerController = AnimationController(
      vsync: this,
      duration: PlazaDurations.drawerSlide,
    )..addStatusListener(_handleDrawerStatus);
    ComicSource.availabilityChanges.addListener(_sources);
    api.addListener(_changed);
    _bridge = StateController.findOrNull<AiMainNavBridge>();
    _bridge?.addNavigationListener(_handleBridgeChanged);
    PlazaPreferences.instance.load();
    _changed();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!TickerMode.valuesOf(context).enabled ||
        ModalRoute.of(context)?.isCurrent == false) {
      _closeDrawer(immediate: true);
    }
  }

  @override
  void deactivate() {
    _closeDrawer(immediate: true);
    super.deactivate();
  }

  @override
  void dispose() {
    _closeDrawer(immediate: true);
    _bridge?.removeNavigationListener(_handleBridgeChanged);
    ComicSource.availabilityChanges.removeListener(_sources);
    api.removeListener(_changed);
    _drawerController.removeStatusListener(_handleDrawerStatus);
    _drawerController.dispose();
    super.dispose();
  }

  void _handleBridgeChanged() {
    if (!mounted) return;
    final bridge = _bridge;
    if (bridge != null && !bridge.isPlazaActive) {
      _closeDrawer(immediate: true);
    }
  }

  void _handleDrawerStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed) {
      _removeDrawerOverlay();
      _clearDrawerHistory();
      _drawerOpen = false;
    } else if (status == AnimationStatus.completed) {
      _drawerOpen = true;
    }
  }

  void _ensureDrawerHistory() {
    if (_drawerHistory != null) return;
    final route = ModalRoute.of(context);
    if (route == null) return;
    final entry = LocalHistoryEntry(
      onRemove: () {
        _drawerHistory = null;
        if (mounted) _closeDrawer(removeHistory: false);
      },
    );
    _drawerHistory = entry;
    route.addLocalHistoryEntry(entry);
  }

  void _clearDrawerHistory() {
    final entry = _drawerHistory;
    _drawerHistory = null;
    entry?.remove();
  }

  void _ensureDrawerOverlay() {
    if (_drawerOverlay != null || !mounted) return;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;
    final entry = OverlayEntry(builder: _buildDrawerOverlay);
    _drawerOverlay = entry;
    overlay.insert(entry);
  }

  void _removeDrawerOverlay() {
    final entry = _drawerOverlay;
    _drawerOverlay = null;
    entry?.remove();
  }

  void _refreshDrawerOverlay() {
    _drawerOverlay?.markNeedsBuild();
  }

  void _openDrawer() {
    if (!mounted) return;
    _ensureDrawerOverlay();
    _ensureDrawerHistory();
    _drawerOpen = true;
    if (MediaQuery.maybeDisableAnimationsOf(context) == true) {
      _drawerController.value = 1;
    } else {
      _drawerController.forward();
    }
  }

  void _closeDrawer({bool immediate = false, bool removeHistory = true}) {
    if (removeHistory) {
      final entry = _drawerHistory;
      _drawerHistory = null;
      entry?.remove();
    }
    _drawerOpen = false;
    if (immediate || MediaQuery.maybeDisableAnimationsOf(context) == true) {
      _drawerController.stop();
      _drawerController.value = 0;
      _removeDrawerOverlay();
    } else if (_drawerController.value > 0) {
      _drawerController.reverse();
    } else {
      _removeDrawerOverlay();
    }
  }

  void _beginDrawerDrag(DragStartDetails _) {
    _drawerController.stop();
    _ensureDrawerOverlay();
    _ensureDrawerHistory();
  }

  void _updateDrawerDrag(DragUpdateDetails details) {
    final delta = (details.primaryDelta ?? details.delta.dx) / _drawerWidth;
    _drawerController.value = (_drawerController.value + delta).clamp(0.0, 1.0);
  }

  void _endDrawerDrag(DragEndDetails details, {required bool closing}) {
    final velocity = details.primaryVelocity ?? details.velocity.pixelsPerSecond.dx;
    final open = closing
        ? (velocity > 420 || (velocity >= -420 && _drawerController.value >= 0.76))
        : (velocity > 420 || (velocity >= -420 && _drawerController.value >= 0.32));
    if (open) {
      _openDrawer();
    } else {
      _closeDrawer();
    }
  }

  void _cancelDrawerDrag() {
    if (_drawerController.value <= 0 && !_drawerController.isAnimating) {
      _clearDrawerHistory();
      _removeDrawerOverlay();
      return;
    }
    if (_drawerController.value >= 0.5) {
      _openDrawer();
    } else {
      _closeDrawer();
    }
  }

  Widget _buildDrawerOverlay(BuildContext overlayContext) {
    final cs = Theme.of(context).colorScheme;
    final width = math.min(312.0, MediaQuery.sizeOf(overlayContext).width * 0.86);
    _drawerWidth = width;
    return AnimatedBuilder(
      animation: _drawerController,
      builder: (_, __) {
        final reveal = Curves.easeOutCubic.transform(_drawerController.value);
        if (reveal <= 0 && !_drawerController.isAnimating && !_drawerOpen) {
          return const SizedBox.shrink();
        }
        return Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                key: const ValueKey('plaza-drawer-scrim'),
                behavior: HitTestBehavior.opaque,
                onTap: () => _closeDrawer(),
                onHorizontalDragStart: _beginDrawerDrag,
                onHorizontalDragUpdate: _updateDrawerDrag,
                onHorizontalDragEnd: (d) => _endDrawerDrag(d, closing: true),
                onHorizontalDragCancel: _cancelDrawerDrag,
                child: ColoredBox(
                  color: cs.scrim.withValues(alpha: 0.42 * reveal),
                ),
              ),
            ),
            Positioned(
              top: 0,
              bottom: 0,
              width: width,
              left: width * (reveal - 1),
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onHorizontalDragStart: _beginDrawerDrag,
                onHorizontalDragUpdate: _updateDrawerDrag,
                onHorizontalDragEnd: (d) => _endDrawerDrag(d, closing: true),
                onHorizontalDragCancel: _cancelDrawerDrag,
                child: FocusScope(
                  autofocus: true,
                  child: PlazaDrawerPanel(
                    user: api.user,
                    remaining: api.remaining,
                    unread: unread,
                    pendingReports: pendingReports,
                    onClose: () => _closeDrawer(),
                    onOpen: (id) {
                      final label = switch (id) {
                        'account' => '广场账号',
                        'new' => '新建清单',
                        'drafts' => '本地草稿',
                        'mine' => '我的清单',
                        'saved' => '收藏的清单',
                        'recent' => '最近看过',
                        'notifications' => '通知',
                        'proposals' => '协作审批',
                        'admin' => '管理与整改',
                        _ => '广场',
                      };
                      _open(id, label);
                    },
                    onShowPublishNotes: () {
                      _closeDrawer(immediate: true);
                      if (mounted) showPublishNotesSheet(context);
                    },
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _swipeToOpen(Widget child) {
    return RawGestureDetector(
      behavior: HitTestBehavior.translucent,
      gestures: {
        _DrawerOpenDrag:
            GestureRecognizerFactoryWithHandlers<_DrawerOpenDrag>(
          () => _DrawerOpenDrag(debugOwner: this),
          (instance) {
            instance.onStart = _beginDrawerDrag;
            instance.onUpdate = _updateDrawerDrag;
            instance.onEnd = (d) => _endDrawerDrag(d, closing: false);
            instance.onCancel = _cancelDrawerDrag;
          },
        ),
      },
      child: child,
    );
  }

  void _sources() {
    if (mounted) {
      setState(() {
        tier = activeTier;
      });
      _refreshDrawerOverlay();
    }
  }

  void _changed() {
    if (!mounted) return;
    setState(() {
      account = api.user?['id'];
      if (account == null) {
        unread = 0;
        pendingReports = 0;
      }
    });
    _refreshDrawerOverlay();
    if (account != null) _checkUnread();
  }

  Future<void> _checkUnread() async {
    final signed = account;
    try {
      final shelf = activeTier;
      final me = await api.request('/me', query: {'tier': shelf});
      if (!mounted || shelf != activeTier) return;
      if (mounted && api.user?['id'] == signed) {
        setState(() {
          unread = me['unread'] ?? 0;
          pendingReports = me['pendingReports'] ?? 0;
        });
        _refreshDrawerOverlay();
      }
    } catch (_) {/* 断网仍可浏览已有缓存，账号页单独提示登录状态。 */}
  }

  Future<void> _openSettings() async {
    _closeDrawer(immediate: true);
    await Navigator.of(context).push(
      AppPageRoute(
        settings: const RouteSettings(name: 'SettingsPage'),
        builder: (_) => const SettingsPage(initialPage: 11),
      ),
    );
  }

  Future<void> _open(String kind, String title) async {
    _closeDrawer(immediate: true);
    if (kind == 'account') {
      await showPlazaAccount(context);
      return;
    }
    if (kind == 'new') {
      await openPlazaEditor(context);
      return;
    }
    if (kind == 'drafts') {
      await Navigator.of(context)
          .push(MaterialPageRoute<void>(builder: (_) => const PlazaDrafts()));
      return;
    }
    String? query;
    if (kind == 'search') {
      query = await plazaInput(context, '搜索清单、作者、标签或清单编号');
      if (!mounted || query == null || query.isEmpty) return;
      title = query;
    } else if (!api.signedIn) {
      await showPlazaAccount(context);
      if (!mounted || !api.signedIn) return;
    }
    final shelf = activeTier;
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (c) {
      final usePrivate = const {'mine', 'admin', 'notifications'}.contains(kind);
      void detail(String id) =>
          openPlazaDetail(c, id, shelf, privateDetail: usePrivate);
      if (['admin', 'notifications', 'proposals'].contains(kind)) {
        return PlazaInbox(tier: shelf, section: kind, onOpen: detail);
      }
      return Scaffold(
          appBar: AppBar(title: Text(title)),
          body: PlazaFeed(
              tier: shelf,
              kind: query == null ? kind : null,
              query: query ?? '',
              onOpen: detail));
    }));
    if (mounted && api.signedIn) _checkUnread();
  }

  Widget _buildTopBar(BuildContext context, String shelf) {
    final cs = Theme.of(context).colorScheme;
    final colors = PlazaTierColors.of(context);
    final adult = plazaAdultEnabled;
    return Material(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: SizedBox(
            height: 48,
            child: Row(
              children: [
                Tooltip(
                  message: '广场菜单',
                  child: Semantics(
                    button: true,
                    label: '广场，打开侧栏',
                    child: InkWell(
                      key: const ValueKey('plaza-title'),
                      borderRadius: BorderRadius.circular(10),
                      onTap: _openDrawer,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                          minWidth: 48,
                          minHeight: 48,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Badge(
                                isLabelVisible: unread > 0,
                                child: Icon(
                                  Icons.toc_rounded,
                                  size: 18,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(width: 4),
                              Text('广场', style: PlazaType.pageTitle(context)),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Flexible(
                  fit: FlexFit.loose,
                  child: SizedBox(
                    width: adult ? 124 : 72,
                    child: PlazaSegmentedTabs<String>(
                      selected: shelf,
                      enabled: adult,
                      semanticGroupLabel: '浏览档位',
                      trackHeight: 34,
                      trackPadding: 2.5,
                      outerRadius: 10,
                      innerRadius: 7,
                      fontSize: 12,
                      labelHorizontalPadding: 2,
                      onChanged: adult
                          ? (v) {
                              if (v == tier) return;
                              setState(() {
                                tier = v;
                                pendingReports = 0;
                              });
                              if (api.signedIn) _checkUnread();
                            }
                          : null,
                      segments: [
                        PlazaSegment(
                          value: 'all_age',
                          label: '全年龄',
                          tone: colors.allAges,
                        ),
                        if (adult)
                          PlazaSegment(
                            value: 'r18',
                            label: 'R18',
                            tone: colors.r18,
                          ),
                      ],
                    ),
                  ),
                ),
                const Spacer(),
                IconButton(
                  key: const ValueKey('plaza-search-button'),
                  tooltip: '搜索广场',
                  onPressed: () => _open('search', '搜索'),
                  icon: Icon(Icons.search_rounded, color: cs.onSurface),
                ),
                IconButton(
                  key: const ValueKey('plaza-settings-button'),
                  tooltip: '广场设置',
                  onPressed: _openSettings,
                  icon: Icon(Icons.settings_outlined, color: cs.onSurface),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final shelf = activeTier;
    _drawerWidth = math.min(312.0, MediaQuery.sizeOf(context).width * 0.86);
    return Scaffold(
      body: Column(
        children: [
          _buildTopBar(context, shelf),
          Expanded(
            child: _swipeToOpen(
              PlazaFeed(
                key: ValueKey((api.endpoint, shelf)),
                tier: shelf,
                shelf: _shelves.putIfAbsent(shelf, PlazaShelfState.new),
                onOpen: (id) => openPlazaDetail(context, id, shelf),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
