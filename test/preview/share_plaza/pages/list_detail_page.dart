/// 分享清单详情页：从广场卡片进入，沿用进入时的档位可见性。
///
/// * 全年龄档：只展示 [ShareList.visibleItems]（safe 条目）；混合清单顶部/条目
///   区有「已筛选」说明，不出现被隐藏条目的封面或数量；
/// * R18 档：展示全部条目；仅 R18 清单只能从 R18 档进入；
/// * 漫画条目按「已下载」页详细档（`DownloadedComicTile`）的整卡观感在本稿
///   本地复刻（`ShareItemTile`）：左大封面、右标题/作者/作品标签（默认 2 行）、
///   单行自定义标签（最多 3 个 + `+剩余数`）、底部来源 ID/大小 + 备注提示 +
///   来源徽标；整卡可点、打开时浅紫选中底；无 01/02 序号、无行尾 chevron；
/// * 点击整卡 → [showShareItemDetail]：移动端大面积底部 sheet（初始约 86%，
///   可上拉至 94%）；宽屏（逻辑宽 ≥ 720）改为右侧面板；sheet 内展示完整
///   来源标签 / 自定义标签（全部，不截断）/ 清单备注（note 为空时隐藏）；
/// * 条目区只消费 [ShareList.visibleItems] 的结果：全年龄档绝不渲染 R18 项；
/// * 公共 / 半公共清单在 Hero 里显示权限徽标与「编辑」按钮（进编辑器）；
///   仅自己只显示锁与说明、没有编辑入口；条目 sheet 里只有查看与关闭；
/// * 顶部书签是广场会话内的收藏状态：进入时由 [initiallySaved] 初始化，
///   点按切换后经 [onSavedChanged] 回传给广场页（不落盘；独立打开时退化为
///   本地切换 + 轻提示）；广场侧栏「我的收藏清单」读的就是这份状态；
/// * 返回后广场的滚动与档位状态由底层页面保留。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:picakeep/components/comic_selection_frame.dart';

import '../editor_entry.dart';
import '../like_store.dart';
import '../local_library_store.dart';
import '../mock_data.dart';
import '../models.dart';
import '../moderation_store.dart';
import '../preview_controller.dart';
import '../tokens.dart';
import '../widgets/cover_art.dart';
import '../widgets/list_admin_flag_badges.dart';
import '../widgets/moderation_notice.dart';
import '../widgets/plaza_feedback.dart';
import '../widgets/share_destination_sheet.dart';
import '../widgets/share_item_detail_sheet.dart';
import '../widgets/share_item_tile.dart';
import '../widgets/shelf_badge.dart';
import 'list_rectify_page.dart';
import 'list_report_page.dart';
import 'my_lists_page.dart';
import 'user_profile_page.dart';

class ListDetailPage extends StatefulWidget {
  const ListDetailPage({
    super.key,
    required this.list,
    required this.shelf,
    this.initiallySaved = false,
    this.onSavedChanged,
  });

  final ShareList list;
  final ShareShelf shelf;

  /// 进入详情时是否已收藏（来自广场页的会话内收藏集合）。
  final bool initiallySaved;

  /// 书签切换后的回调（true = 已收藏）。广场页用它更新 `_savedListIds`。
  final ValueChanged<bool>? onSavedChanged;

  @override
  State<ListDetailPage> createState() => _ListDetailPageState();
}

class _ListDetailPageState extends State<ListDetailPage> {
  bool _saved = false;

  /// 当前打开了详情 sheet 的条目下标（浅紫选中底）；null = 没开。
  int? _openItemIndex;

  /// 条目多选态（长按任意条目进入）。选中下标以当前档位可见条目为准。
  bool _selecting = false;
  final Set<int> _selectedItemIndexes = <int>{};
  bool _selectionSheetOpen = false;

  @override
  void initState() {
    super.initState();
    _saved = widget.initiallySaved;
    PlazaLikeStore.instance.addListener(_onLikeChanged);
    PlazaLocalLibraryStore.instance.addListener(_onLocalLibraryChanged);
  }

  @override
  void dispose() {
    PlazaLikeStore.instance.removeListener(_onLikeChanged);
    PlazaLocalLibraryStore.instance.removeListener(_onLocalLibraryChanged);
    super.dispose();
  }

  void _onLikeChanged() {
    if (mounted) setState(() {});
  }

  void _onLocalLibraryChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant ListDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 外部收藏状态变化（或换了清单）时同步书签；用户点按只走 _toggleSaved，
    // 两者不会互相覆盖：路由里的详情页不随广场页 setState 重建。
    if (oldWidget.list.id != widget.list.id ||
        oldWidget.initiallySaved != widget.initiallySaved) {
      _saved = widget.initiallySaved;
    }
  }

  void _toggleSaved() {
    final bool next = !_saved;
    setState(() => _saved = next);
    widget.onSavedChanged?.call(next);
    showPlazaMessage(context, next ? '已收藏这份清单' : '已取消收藏');
  }

  /// 顶栏分享：复制清单 ID（当前搜索就是按这个 ID 搜）。
  Future<void> _copyListId() async {
    await Clipboard.setData(ClipboardData(text: widget.list.id));
    if (!mounted) return;
    showPlazaMessage(context, '已复制清单 ID：${widget.list.id}');
  }

  void _toggleLike() {
    final bool liked = PlazaLikeStore.instance.toggleLike(widget.list.id);
    showPlazaMessage(context, liked ? '已点赞这份清单' : '已取消点赞');
  }

  /// 长按条目 → 进入多选并选中该项（同已下载 / 本地收藏的长按进入）。
  void _enterSelection(int index) {
    if (_selecting) return;
    final List<ShareItem> visible = widget.list.visibleItems(widget.shelf);
    if (index < 0 || index >= visible.length) return;
    setState(() {
      _openItemIndex = null;
      _selecting = true;
      _selectedItemIndexes
        ..clear()
        ..add(index);
    });
  }

  /// 选择态点按 / 长按条目：切换选中；清空则自动退出多选。
  void _toggleSelect(int index) {
    if (!_selecting) return;
    final int total = widget.list.visibleItems(widget.shelf).length;
    setState(() {
      if (!_selectedItemIndexes.remove(index) && index >= 0 && index < total) {
        _selectedItemIndexes.add(index);
      }
      if (_selectedItemIndexes.isEmpty) _selecting = false;
    });
  }

  void _exitSelection() {
    if (!_selecting) return;
    setState(() {
      _selecting = false;
      _selectedItemIndexes.clear();
    });
  }

  /// 顶栏「全选 / 取消全选」；取消全选后退出多选（与取消/关闭同一终态）。
  void _toggleSelectAll() {
    final int total = widget.list.visibleItems(widget.shelf).length;
    if (total == 0) return;
    setState(() {
      if (_selectedItemIndexes.length == total) {
        _selectedItemIndexes.clear();
        _selecting = false;
      } else {
        _selectedItemIndexes
          ..clear()
          ..addAll(List<int>.generate(total, (int i) => i));
      }
    });
  }

  /// 选择态「收藏到本地」：复用刚做的两档去向面板（收藏到本地 / 分享到广场）。
  Future<void> _collectSelected() async {
    if (_selectionSheetOpen || _selectedItemIndexes.isEmpty) return;
    _selectionSheetOpen = true;
    try {
      await showShareDestinationSheet(
        context,
        selectedCount: _selectedItemIndexes.length,
        draftLists: <ShareList>[
          for (final MyListEntry entry in MyListsSampleData.drafts) entry.list,
        ],
        onConfirmed: _handleSelectionDestination,
      );
    } finally {
      _selectionSheetOpen = false;
    }
  }

  void _handleSelectionDestination(ShareDestinationResult result) {
    if (!mounted) return;
    switch (result.destination) {
      case ShareDestination.localFavorites:
        showPlazaMessage(
          context,
          '已添加 ${result.itemCount} 本到 ${result.folderNames.length} 个收藏夹',
        );
      case ShareDestination.plazaDraft:
        showPlazaMessage(
          context,
          result.isNewDraft
              ? '已保存到新清单「${result.draftTitle ?? '未命名清单'}」'
              : '已保存到本地草稿「${result.draftTitle ?? ''}」',
        );
    }
    _exitSelection();
  }

  void _exportSelection() {
    showPlazaMessage(
      context,
      '预览占位：将导出所选 ${_selectedItemIndexes.length} 项的清单',
    );
  }

  void _downloadSelection() {
    showPlazaMessage(
      context,
      '预览占位：将下载所选 ${_selectedItemIndexes.length} 条作品',
    );
  }

  /// 点整卡 → 弹大面积详情（移动底部 sheet / 宽屏右侧面板）。
  /// 浏览页：只查看；「查看详情 / 阅读」在预览里以占位提示承接（正式实现跳
  /// 来源作品详情页 / 阅读器）；条目 sheet 里没有编辑按钮。
  Future<void> _openItem(int index) async {
    final List<ShareItem> visible = widget.list.visibleItems(widget.shelf);
    if (index < 0 || index >= visible.length) return;
    setState(() => _openItemIndex = index);
    final ShareItemDetailAction? action = await showShareItemDetail(
      context,
      list: widget.list,
      shelf: widget.shelf,
      index: index,
      item: visible[index],
    );
    if (!mounted) return;
    setState(() => _openItemIndex = null);
    if (action == ShareItemDetailAction.viewDetail) {
      showPlazaMessage(context, '预览占位：将打开来源作品详情页');
    } else if (action == ShareItemDetailAction.read) {
      showPlazaMessage(context, '预览占位：将进入阅读页');
    }
  }

  /// 点 hero 作者块（头像＋昵称＋签名）→ 该用户的用户页；自己的清单即我的页。
  void _openAuthor(ShareAuthor author) {
    Navigator.of(context).push<void>(
      buildUserProfileRoute(user: author, shelf: widget.shelf),
    );
  }

  /// 公共 / 半公共清单的编辑入口：公共改动直接生效；半公共提交后需作者确认。
  void _openEditor() {
    Navigator.of(context).push<void>(
      SharePlazaEditorEntry.editRoute(
        list: widget.list,
        shelf: widget.shelf,
        isOwner: SharePlazaMock.isCurrentUser(widget.list.author),
      ),
    );
  }

  bool get _isAdmin => SharePlazaMock.currentUser.isAdmin;

  bool get _isOwner => SharePlazaMock.isCurrentUser(widget.list.author);

  Future<void> _openReport() async {
    final bool? submitted = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (BuildContext context) => ListReportPage(list: widget.list),
      ),
    );
    if (!mounted || submitted != true) return;
    showPlazaMessage(context, '举报已提交，等待管理员处理');
  }

  Future<void> _openRectify() async {
    if (!_isAdmin) return;
    final String? message = await Navigator.of(context).push<String>(
      MaterialPageRoute<String>(
        builder: (BuildContext context) => ListRectifyPage(list: widget.list),
      ),
    );
    if (!mounted || message == null) return;
    showPlazaMessage(context, message);
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: ModerationStore.instance,
      builder: (BuildContext context, Widget? child) {
        final ModerationStore store = ModerationStore.instance;
        final RemovedListInfo? removed = store.removedListFor(widget.list.id);
        final BannedUserInfo? banned = store.bannedUserFor(widget.list.author);
        if (removed != null || banned != null) {
          return _buildUnavailable(context, removed, banned);
        }
        return _buildBrowseContent(context);
      },
    );
  }

  /// 已下架清单 / 被封禁作者的公开详情：只显示红色状态与管理员备注，不展示
  /// 正文与条目；返回/书签顶栏保留，无编辑入口。
  Widget _buildUnavailable(
    BuildContext context,
    RemovedListInfo? removed,
    BannedUserInfo? banned,
  ) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: cs.surface,
      body: SafeArea(
        bottom: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
            child: Column(
              children: <Widget>[
                _DetailTopBar(
                  onBack: () => Navigator.of(context).maybePop(),
                  onRectify: _isAdmin ? _openRectify : null,
                ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
                    children: <Widget>[
                      if (removed != null)
                        ModerationNoticeCard(
                          key: const ValueKey<String>(
                            'detail-removed-notice',
                          ),
                          icon: Icons.gavel_rounded,
                          title: '该清单已被下架',
                          subtitle:
                              '《${widget.list.title}》 · ${widget.list.author.nickname}',
                          note: removed.note,
                        ),
                      if (removed != null && banned != null)
                        const SizedBox(height: 12),
                      if (banned != null)
                        ModerationNoticeCard(
                          key: const ValueKey<String>('detail-banned-notice'),
                          icon: Icons.block_rounded,
                          title: '该用户已被封禁',
                          subtitle:
                              '${widget.list.author.nickname} · GitHub ID · ${widget.list.author.githubId}',
                          note: banned.note,
                        ),
                      const SizedBox(height: 20),
                      Text(
                        '该内容暂不可浏览。',
                        textAlign: TextAlign.center,
                        style: PlazaType.meta(context),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBrowseContent(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final ShareList list = widget.list;
    final ShareShelf shelf = widget.shelf;
    final List<ShareItem> visible = list.visibleItems(shelf);
    final bool filtered = list.needsFilterNote(shelf);
    final bool liked = PlazaLikeStore.instance.isLiked(list.id);
    final int likeCount = PlazaLikeStore.instance.likeCount(list.id);
    // 广场设置「作品标签行数」（默认 2）；独立打开详情时没有 PreviewScope
    // 也回退到默认 2。
    final int workTagRows = PreviewScope.maybeOf(context)?.workTagRows ?? 2;
    final List<Widget> itemTiles = visible.isEmpty
        ? const <Widget>[_EmptyItems()]
        : <Widget>[
            for (int index = 0; index < visible.length; index++)
              ComicSelectionFrame(
                key: ValueKey<String>('detail-selection-wrap-$index'),
                frameKey: ValueKey<String>('detail-selection-frame-$index'),
                selected: _selecting && _selectedItemIndexes.contains(index),
                radius: 14,
                margin: EdgeInsets.zero,
                child: ShareItemTile(
                  index: index,
                  item: visible[index],
                  selected: !_selecting && _openItemIndex == index,
                  selectionMode: _selecting,
                  selectionSelected:
                      _selecting && _selectedItemIndexes.contains(index),
                  workTagRows: workTagRows,
                  locallyDownloaded: PlazaLocalLibraryStore.instance
                      .isLocallyDownloaded(visible[index]),
                  onTap: () =>
                      _selecting ? _toggleSelect(index) : _openItem(index),
                  onLongPress: () => _selecting
                      ? _toggleSelect(index)
                      : _enterSelection(index),
                ),
              ),
          ];

    return PopScope<Object?>(
      canPop: !_selecting,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (!didPop && _selecting) _exitSelection();
      },
      child: Scaffold(
        backgroundColor: cs.surface,
        bottomNavigationBar: _selecting
            ? _DetailSelectionBar(
                selectedCount: _selectedItemIndexes.length,
                onFavorite: _collectSelected,
                onExportManifest: _exportSelection,
                onCancel: _exitSelection,
                onDownload: _downloadSelection,
              )
            : null,
        body: SafeArea(
          bottom: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
              child: Column(
                children: <Widget>[
                  if (_selecting)
                    _DetailSelectionTopBar(
                      selectedCount: _selectedItemIndexes.length,
                      allSelected:
                          _selectedItemIndexes.length == visible.length,
                      onExit: _exitSelection,
                      onToggleAll: _toggleSelectAll,
                    )
                  else
                    _DetailTopBar(
                      onBack: () => Navigator.of(context).maybePop(),
                      onShare: _copyListId,
                      onRectify: _isAdmin ? _openRectify : null,
                      onReport: !_isOwner ? _openReport : null,
                    ),
                  Expanded(
                    child: ListView(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                      children: <Widget>[
                        _HeroCard(
                          list: list,
                          shelf: shelf,
                          visible: visible,
                          onAuthorTap: () => _openAuthor(list.author),
                          saved: _saved,
                          onToggleSaved: _toggleSaved,
                          liked: liked,
                          likeCount: likeCount,
                          onToggleLike: _toggleLike,
                          onEdit: _openEditor,
                        ),
                        const SizedBox(height: PlazaSpace.xl),
                        _SectionHeader(
                          title: '清单条目',
                          updatedLabel: list.updatedLabel,
                          trailing: filtered
                              ? '本档 ${visible.length} 条'
                              : '共 ${visible.length} 条',
                        ),
                        const SizedBox(height: 10),
                        if (filtered) ...<Widget>[
                          const _FilterNote(),
                          const SizedBox(height: 10),
                        ],
                        ...itemTiles,
                      ],
                    ),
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

// ───────────────────────────── 顶栏 ─────────────────────────────

/// 多选态顶栏：退出多选 + 已选择 N 个项目 + 全选 / 取消全选。
/// 对齐已下载 / 本地收藏的多选顶栏（关闭 + 计数 + 快捷操作）。
class _DetailSelectionTopBar extends StatelessWidget {
  const _DetailSelectionTopBar({
    required this.selectedCount,
    required this.allSelected,
    required this.onExit,
    required this.onToggleAll,
  });

  final int selectedCount;
  final bool allSelected;
  final VoidCallback onExit;
  final VoidCallback onToggleAll;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: SizedBox(
        height: 48,
        child: Row(
          children: <Widget>[
            IconButton(
              key: const ValueKey<String>('detail-selection-close'),
              tooltip: '退出多选',
              onPressed: onExit,
              icon: Icon(Icons.close_rounded, color: cs.onSurface),
            ),
            const SizedBox(width: 2),
            Expanded(
              child: Text(
                '已选择 $selectedCount 个项目',
                key: const ValueKey<String>('detail-selection-title'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PlazaType.pageTitle(context),
              ),
            ),
            TextButton(
              key: const ValueKey<String>('detail-selection-all'),
              onPressed: onToggleAll,
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 48),
                padding: const EdgeInsets.symmetric(horizontal: 10),
              ),
              child: Text(allSelected ? '取消全选' : '全选'),
            ),
            const SizedBox(width: 2),
          ],
        ),
      ),
    );
  }
}

/// 多选态底部操作栏：结构对齐在线收藏 / 在线搜索的 BatchDownloadActionBar：
/// 已选 N 项 → [收藏到本地] → [导出清单] → 取消 → 下载。
/// 收藏入口接两档去向面板；导出 / 下载在原预览里为占位反馈。
class _DetailSelectionBar extends StatelessWidget {
  const _DetailSelectionBar({
    required this.selectedCount,
    required this.onFavorite,
    required this.onExportManifest,
    required this.onCancel,
    required this.onDownload,
  });

  final int selectedCount;
  final VoidCallback onFavorite;
  final VoidCallback onExportManifest;
  final VoidCallback onCancel;
  final VoidCallback onDownload;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surfaceContainer,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: cs.outlineVariant)),
        ),
        child: SafeArea(
          top: false,
          child: SizedBox(
            height: 64,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '已选 $selectedCount 项',
                      key: const ValueKey<String>('detail-selection-count'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: PlazaType.body(context).copyWith(fontSize: 13),
                    ),
                  ),
                  IconButton(
                    key: const ValueKey<String>('detail-selection-favorite'),
                    tooltip: '收藏到本地',
                    onPressed: selectedCount == 0 ? null : onFavorite,
                    icon: const Icon(Icons.bookmark_add_outlined),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    key: const ValueKey<String>('detail-selection-export'),
                    tooltip: '导出清单',
                    onPressed: selectedCount == 0 ? null : onExportManifest,
                    icon: const Icon(Icons.assignment_outlined),
                  ),
                  const SizedBox(width: 4),
                  TextButton.icon(
                    key: const ValueKey<String>('detail-selection-cancel'),
                    onPressed: onCancel,
                    icon: const Icon(Icons.close, size: 18),
                    label: const Text('取消'),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      textStyle: PlazaType.action(context).copyWith(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  FilledButton.icon(
                    key: const ValueKey<String>('detail-selection-download'),
                    onPressed: selectedCount == 0 ? null : onDownload,
                    icon: const Icon(Icons.download_outlined, size: 18),
                    label: const Text('下载'),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      textStyle: PlazaType.action(context).copyWith(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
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

class _DetailTopBar extends StatelessWidget {
  const _DetailTopBar({
    required this.onBack,
    this.onShare,
    this.onRectify,
    this.onReport,
  });

  final VoidCallback onBack;
  final VoidCallback? onShare;
  final VoidCallback? onRectify;
  final VoidCallback? onReport;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: SizedBox(
        height: 48,
        child: Row(
          children: <Widget>[
            IconButton(
              onPressed: onBack,
              tooltip: '返回广场',
              icon: Icon(Icons.arrow_back_rounded, color: cs.onSurface),
            ),
            const SizedBox(width: 2),
            Expanded(
              child: Text(
                '清单详情',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PlazaType.pageTitle(context),
              ),
            ),
            if (onRectify != null)
              IconButton(
                key: const ValueKey<String>('detail-rectify-button'),
                onPressed: onRectify,
                tooltip: '整改',
                icon: Icon(
                  Icons.build_circle_outlined,
                  color: cs.primary,
                ),
              ),
            if (onReport != null)
              IconButton(
                key: const ValueKey<String>('detail-report-button'),
                onPressed: onReport,
                tooltip: '举报',
                icon: Icon(Icons.flag_outlined, color: cs.onSurface),
              ),
            if (onShare != null)
              IconButton(
                key: const ValueKey<String>('detail-share-button'),
                onPressed: onShare,
                tooltip: '分享清单（复制 ID）',
                icon: Icon(Icons.share_outlined, color: cs.onSurface),
              ),
          ],
        ),
      ),
    );
  }
}

// ───────────────────────────── 清单主卡 ─────────────────────────────

class _HeroCard extends StatelessWidget {
  const _HeroCard({
    required this.list,
    required this.shelf,
    required this.visible,
    required this.onAuthorTap,
    required this.saved,
    required this.onToggleSaved,
    required this.liked,
    required this.likeCount,
    required this.onToggleLike,
    required this.onEdit,
  });

  final ShareList list;
  final ShareShelf shelf;
  final List<ShareItem> visible;
  final VoidCallback onAuthorTap;
  final bool saved;
  final VoidCallback onToggleSaved;
  final bool liked;
  final int likeCount;
  final VoidCallback onToggleLike;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    // 仅自己的权限行只给作者本人看；别人看清单时整行不显示。
    final bool showPermissionLine = list.permission.isCollaborative ||
        SharePlazaMock.isCurrentUser(list.author);
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool narrow = constraints.maxWidth < 330;
        final double hPad = narrow ? 14 : PlazaSpace.lg;
        final double deckWidth = narrow ? 84 : 96;
        final double gap = narrow ? 12 : 14;
        return Container(
          padding: EdgeInsets.fromLTRB(hPad, hPad, hPad, 14),
          decoration: BoxDecoration(
            color: cs.surfaceContainer,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  CoverDeck(items: visible, width: deckWidth),
                  SizedBox(width: gap),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          list.title,
                          style: PlazaType.heroTitle(context),
                        ),
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          child: Semantics(
                            button: true,
                            label: '打开 ${list.author.nickname} 的用户页',
                            child: Material(
                              type: MaterialType.transparency,
                              child: InkWell(
                                key: const ValueKey<String>(
                                  'detail-author-block',
                                ),
                                onTap: onAuthorTap,
                                borderRadius: BorderRadius.circular(10),
                                child: ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(minHeight: 48),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 2,
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: <Widget>[
                                        Row(
                                          children: <Widget>[
                                            AuthorAvatar(
                                              author: list.author,
                                              size: 24,
                                            ),
                                            const SizedBox(width: 6),
                                            Expanded(
                                              child: Text(
                                                list.author.nickname,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: PlazaType.meta(
                                                  context,
                                                  color: cs.onSurface,
                                                  fontWeight: FontWeight.w600,
                                                ).copyWith(fontSize: 12.5),
                                              ),
                                            ),
                                            Icon(
                                              Icons.chevron_right_rounded,
                                              size: 18,
                                              color: cs.onSurfaceVariant
                                                  .withValues(alpha: 0.7),
                                            ),
                                          ],
                                        ),
                                        if (list.author.signature
                                            .isNotEmpty) ...<Widget>[
                                          const SizedBox(height: 4),
                                          Text(
                                            list.author.signature,
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                            style: PlazaType.meta(context),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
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
              const SizedBox(height: 14),
              Text(
                list.description,
                style: PlazaType.body(
                  context,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: PlazaSpace.md),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  // 档位徽标作为第一颗，排在清单自定义标签之前。
                  ShelfBadge(list: list, shelf: shelf),
                  ListAdminFlagBadges(listId: list.id),
                  for (final String tag in list.tags) TagPill(label: '#$tag'),
                ],
              ),
              if (showPermissionLine) ...<Widget>[
                const SizedBox(height: PlazaSpace.md),
                _PermissionLine(permission: list.permission, onEdit: onEdit),
                const SizedBox(height: PlazaSpace.md),
              ] else
                const SizedBox(height: PlazaSpace.md),
              Divider(
                height: 1,
                thickness: 0.8,
                color: cs.outlineVariant.withValues(alpha: 0.8),
              ),
              const SizedBox(height: 10),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Text(
                              '清单 ID',
                              style: PlazaType.meta(context).copyWith(
                                fontSize: 10.5,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Icon(
                              Icons.visibility_outlined,
                              size: 12.5,
                              color: cs.onSurfaceVariant,
                            ),
                            const SizedBox(width: 2),
                            Expanded(
                              child: Text(
                                '浏览 ${_formatPlazaViewCount(SharePlazaMock.viewCountFor(list.id))}',
                                key: const ValueKey<String>(
                                  'detail-view-count',
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: PlazaType.meta(context).copyWith(
                                  fontSize: 10.5,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          list.id,
                          key: const ValueKey<String>('detail-list-id'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: PlazaType.meta(
                            context,
                            color: cs.onSurface,
                            fontWeight: FontWeight.w600,
                          ).copyWith(fontSize: 12.5, letterSpacing: 0.2),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  _LikeButton(
                    liked: liked,
                    count: likeCount,
                    onTap: onToggleLike,
                  ),
                  const SizedBox(width: 6),
                  _BookmarkButton(
                    saved: saved,
                    onTap: onToggleSaved,
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 清单权限行：公共 / 半公共显示彩色徽标与编辑按钮；仅自己只给锁和说明。
class _PermissionLine extends StatelessWidget {
  const _PermissionLine({required this.permission, required this.onEdit});

  final ShareListPermission permission;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool collaborative = permission.isCollaborative;
    final Color badgeBackground = permission == ShareListPermission.public
        ? cs.secondaryContainer
        : cs.tertiaryContainer;
    final Color badgeForeground = permission == ShareListPermission.public
        ? cs.onSecondaryContainer
        : cs.onTertiaryContainer;
    final IconData icon = switch (permission) {
      ShareListPermission.public => Icons.groups_2_outlined,
      ShareListPermission.semiPublic => Icons.how_to_reg_outlined,
      ShareListPermission.private => Icons.lock_outline_rounded,
    };
    return Row(
      key: const ValueKey<String>('detail-permission-row'),
      children: <Widget>[
        Expanded(
          child: Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              if (collaborative)
                Container(
                  key: const ValueKey<String>('detail-permission-badge'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: badgeBackground,
                    borderRadius: BorderRadius.circular(PlazaRadius.pill),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(icon, size: 13, color: badgeForeground),
                      const SizedBox(width: 3),
                      Text(
                        permission.label,
                        style: PlazaType.meta(
                          context,
                          color: badgeForeground,
                          fontWeight: FontWeight.w600,
                        ).copyWith(fontSize: 11),
                      ),
                    ],
                  ),
                )
              else
                Icon(icon, size: 14, color: cs.onSurfaceVariant),
              Text(
                permission.detailHint,
                key: const ValueKey<String>('detail-permission-hint'),
                style: PlazaType.meta(
                  context,
                  color: collaborative ? cs.onSurface : cs.onSurfaceVariant,
                ).copyWith(fontSize: 11.5),
              ),
            ],
          ),
        ),
        if (collaborative) ...<Widget>[
          const SizedBox(width: 8),
          TextButton.icon(
            key: const ValueKey<String>('detail-permission-edit-button'),
            onPressed: onEdit,
            icon: const Icon(Icons.edit_outlined, size: 15),
            label: const Text(
              '编辑',
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
            ),
            style: TextButton.styleFrom(
              minimumSize: const Size(48, 44),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              foregroundColor: cs.primary,
            ),
          ),
        ],
      ],
    );
  }
}

/// Hero 底部的点赞按钮：心形 + 赞数；点亮后主色容器底，再点取消。
class _LikeButton extends StatelessWidget {
  const _LikeButton({
    required this.liked,
    required this.count,
    required this.onTap,
  });

  final bool liked;
  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Tooltip(
      message: liked ? '取消点赞' : '点赞',
      waitDuration: const Duration(milliseconds: 500),
      child: Semantics(
        button: true,
        toggled: liked,
        label: liked ? '取消点赞，当前 $count 个赞' : '点赞，当前 $count 个赞',
        child: TextButton.icon(
          key: const ValueKey<String>('detail-like-button'),
          onPressed: onTap,
          icon: Icon(
            liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
            size: 18,
          ),
          label: Text(
            '$count',
            key: const ValueKey<String>('detail-like-count'),
          ),
          style: TextButton.styleFrom(
            minimumSize: const Size(0, 48),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            foregroundColor:
                liked ? cs.onPrimaryContainer : cs.onSurfaceVariant,
            backgroundColor:
                liked ? cs.primaryContainer : cs.surfaceContainerLow,
            shape: const StadiumBorder(),
            side: BorderSide(
              color: liked
                  ? cs.primary.withValues(alpha: 0.35)
                  : cs.outlineVariant,
            ),
            textStyle: PlazaType.meta(
              context,
              fontWeight: FontWeight.w700,
            ).copyWith(fontSize: 12.5),
          ),
        ),
      ),
    );
  }
}

/// 收藏按钮（从顶栏挪到 Hero 底部、点赞右侧）：原 key / tooltip / 收藏态不变。
class _BookmarkButton extends StatelessWidget {
  const _BookmarkButton({required this.saved, required this.onTap});

  final bool saved;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Tooltip(
      message: saved ? '取消收藏' : '收藏这份清单',
      waitDuration: const Duration(milliseconds: 500),
      child: Semantics(
        button: true,
        toggled: saved,
        label: saved ? '取消收藏' : '收藏这份清单',
        // 与点赞同用 TextButton + StadiumBorder：外点击区都是 48，视觉高度一致。
        child: TextButton(
          key: const ValueKey<String>('detail-save-button'),
          onPressed: onTap,
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            foregroundColor: saved ? cs.primary : cs.onSurfaceVariant,
            backgroundColor:
                saved ? cs.primaryContainer : cs.surfaceContainerLow,
            shape: const StadiumBorder(),
            side: BorderSide(
              color: saved
                  ? cs.primary.withValues(alpha: 0.35)
                  : cs.outlineVariant,
            ),
          ),
          child: Icon(
            saved ? Icons.bookmark_rounded : Icons.bookmark_outline_rounded,
            size: 20,
            color: saved ? cs.primary : cs.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

// ───────────────────────────── 条目区 ─────────────────────────────

/// 浏览量千分位（例如 1286 → 1,286）；设计稿 mock，真实数据由服务端下发。
String _formatPlazaViewCount(int value) {
  final String digits = value.toString();
  final StringBuffer buffer = StringBuffer();
  for (int i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) buffer.write(',');
    buffer.write(digits[i]);
  }
  return buffer.toString();
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    required this.title,
    required this.trailing,
    this.updatedLabel = '',
  });

  final String title;
  final String trailing;
  final String updatedLabel;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Row(
      children: <Widget>[
        Container(
          width: 3,
          height: 15,
          decoration: BoxDecoration(
            color: cs.primary,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 8),
        Text(title, style: PlazaType.sectionTitle(context)),
        if (updatedLabel.isNotEmpty) ...<Widget>[
          const SizedBox(width: 10),
          Icon(
            Icons.schedule_rounded,
            size: 13,
            color: cs.onSurfaceVariant,
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              updatedLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: PlazaType.meta(context),
            ),
          ),
          const SizedBox(width: 8),
        ],
        if (updatedLabel.isEmpty) const Spacer(),
        Text(
          trailing,
          style: PlazaType.meta(context).copyWith(fontSize: 12),
        ),
      ],
    );
  }
}

class _FilterNote extends StatelessWidget {
  const _FilterNote();

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
      decoration: BoxDecoration(
        color: cs.secondaryContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.field),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            Icons.filter_alt_outlined,
            size: 16,
            color: cs.onSecondaryContainer,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '本档仅展示全年龄条目，已为你自动筛选。',
              style: PlazaType.bodySmall(
                context,
                color: cs.onSecondaryContainer,
              ).copyWith(fontSize: 12.5, height: 1.45),
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyItems extends StatelessWidget {
  const _EmptyItems();

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(PlazaSpace.xl),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(PlazaRadius.card),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Text(
        '这份清单在这一档暂无可见条目。',
        textAlign: TextAlign.center,
        style: PlazaType.body(context, color: cs.onSurfaceVariant),
      ),
    );
  }
}
