/// 分享清单广场 · 编辑 / 草稿页（真实编辑器，替代占位页）。
///
/// 设计主张：这不是一张通用表单，而是一张「把收藏整理成清单」的安静工作台。
/// 顶部常驻一句「本地草稿 · 保存在本机，发布前不会上传」；只有点了
/// 「预览并发布」并在确认 sheet 里点「发布到广场」，才会真正进入发布模拟，
/// 保存草稿永远只写本地态、不占额度。视觉沿用主稿的暖白纸面 / 墨紫主色 /
/// 淡紫容器 / 细描边 / 柔圆角 / 无重阴影 / 无 emoji。
///
/// 结构：
/// * 48 高自绘顶栏：返回、标题（编辑清单 / 新建清单）、右侧「保存草稿」；
/// * 可滚主体（[ReorderableListView]，header + 条目 + footer）：
///   本地草稿横幅 → 清单标题 / 简介 → 清单标签（固定词表，主题≤5 / 总≤12）
///   → 内容分级（复用 PlazaSegmentedTabs）+ 两档统计条 → 清单权限（公共 /
///   半公共 / 仅自己三档）→ 作品条目（拖动柄 /
///   拖动排序 / 展开卡片 / 删除 / 自定义标签）→ 添加作品；
/// * 底部固定操作栏：轻状态行 + 「保存草稿」+ 主按钮（预览并发布 / 预览并
///   更新 / 完成并返回）；
/// * 返回拦截：有未保存修改 → 「保存草稿 / 放弃修改 / 取消」确认 sheet；没有
///   修改直接返回，不经过确认也不会静默保存；
/// * 发布确认：[showPublishConfirmSheet] 四阶段（确认 / 提交中 / 成功 / 失败
///   重试），成功后本地额度 -1、状态变为「已发布」并显示成功反馈。
///
/// 所有数据都是本地 mock：不联网、不读写磁盘；新建入口预置 3 条全年龄样目。
/// 入口见 `editor_entry.dart` 的 [SharePlazaEditorEntry.editRoute] /
/// [SharePlazaEditorEntry.createRoute]（本文件不反向依赖入口，避免循环）。
library;

import 'dart:convert';

import 'package:flutter/material.dart';

import '../mock_data.dart';
import '../models.dart';
import '../plaza_discovery.dart';
import '../tokens.dart';
import '../widgets/editor_bottom_bar.dart';
import '../widgets/editor_item_card.dart';
import '../widgets/editor_leave_confirm_sheet.dart';
import '../widgets/editor_list_tags_section.dart';
import '../widgets/editor_local_banner.dart';
import '../widgets/editor_models.dart';
import '../widgets/editor_permission_section.dart';
import '../widgets/editor_rating_section.dart';
import '../widgets/editor_style.dart';
import '../widgets/publish_confirm_sheet.dart';
import '../widgets/plaza_list_tag_picker_sheet.dart';
import '../widgets/share_item_detail_sheet.dart';
import 'editor_pick_items_page.dart';

class ShareListEditorPage extends StatefulWidget {
  /// 编辑已有清单：载入它的一份可编辑副本。
  ///
  /// 初始内容分级：仅 R18 清单 → R18；其余（全年龄 / 部分可见）→ 全年龄
  /// （混合清单在全年龄模式下自动过滤，统计条会如实显示两档条数）。
  const ShareListEditorPage.edit({
    super.key,
    required ShareList list,
    required this.shelf,
    this.isOwner,
    this.initialPublishQuota = editorDailyPublishQuota,
  })  : initialList = list,
        isCreate = false;

  /// 新建草稿：预置 3 条全年龄样目；初始分级跟随进入时的浏览档位（R18 档
  /// 新建默认 R18，其余默认全年龄）。
  const ShareListEditorPage.create({
    super.key,
    required this.shelf,
    this.isOwner,
    this.initialPublishQuota = editorDailyPublishQuota,
  })  : initialList = null,
        isCreate = true;

  final ShareList? initialList;

  /// 进入编辑器时所在的浏览档位（编辑模式沿用清单自身分级，仅作接口兼容）。
  final ShareShelf shelf;

  final bool isCreate;

  /// 是否按清单作者本人编辑处理。null 默认 true（我的清单 / 直接编辑入口）；
  /// 从详情编辑他人清单时由调用方显式传 false。
  final bool? isOwner;

  /// 今日剩余发布额度。正式入口固定为 10；仅设计稿测试用来演示「额度用尽」。
  final int initialPublishQuota;

  @override
  State<ShareListEditorPage> createState() => _ShareListEditorPageState();
}

class _ShareListEditorPageState extends State<ShareListEditorPage> {
  late final TextEditingController _titleController;
  late final TextEditingController _descriptionController;
  late final ScrollController _scrollController;

  late ShareShelf _rating;
  ShareListPermission _permission = editorDefaultListPermission;
  late List<EditorItem> _items;
  late List<String> _listTags;
  late int _nextUid;
  late String _savedSignature;
  late int _remainingQuota;

  /// 已展开的条目（按 [EditorItem.uid]）。展开只是浏览状态，不计入未保存修改。
  final Set<String> _expandedItemIds = <String>{};

  bool _showValidation = false;

  DateTime? _savedAt;

  /// 本次编辑会话里是否成功发布过（决定下一次是「发布」还是「更新」）。
  bool _hasPublishedVersion = false;

  /// 最后一次成功发布时的内容签名（与 [_savedSignature] 比较判断「当前保存
  /// 的版本是否就是已发布版本」）。
  String? _publishedSignature;

  /// 最后一次成功发布是更新（用于已发布横幅的「已更新到广场」文案）。
  bool _lastPublishWasUpdate = false;

  /// 轻量互斥位（不是 UI 状态，不需要 setState）。
  bool _leaveSheetOpen = false;
  bool _publishSheetOpen = false;
  bool _publishing = false;

  @override
  void initState() {
    super.initState();
    final ShareList? source = widget.initialList;
    final List<ShareItem> seeds = source?.items ?? editorCreatePresetItems();
    _items = <EditorItem>[
      for (int index = 0; index < seeds.length; index++)
        EditorItem(uid: '$index', item: seeds[index]),
    ];
    _listTags = sanitizePlazaListTags(source?.tags ?? const <String>[]);
    _nextUid = _items.length;
    if (source == null) {
      _rating =
          widget.shelf == ShareShelf.r18 ? ShareShelf.r18 : ShareShelf.allAges;
    } else {
      _rating = source.type == ShareListType.matureOnly
          ? ShareShelf.r18
          : ShareShelf.allAges;
    }
    _permission = source?.permission ?? editorDefaultListPermission;
    _titleController = TextEditingController(text: source?.title ?? '');
    _descriptionController =
        TextEditingController(text: source?.description ?? '');
    _scrollController = ScrollController();
    _titleController.addListener(_handleTextChanged);
    _descriptionController.addListener(_handleTextChanged);
    _remainingQuota = widget.initialPublishQuota;
    _savedSignature = _signature();
  }

  @override
  void dispose() {
    _titleController
      ..removeListener(_handleTextChanged)
      ..dispose();
    _descriptionController
      ..removeListener(_handleTextChanged)
      ..dispose();
    _scrollController.dispose();
    super.dispose();
  }

  // ───────────────────────────── 派生状态 ─────────────────────────────

  void _handleTextChanged() {
    if (!mounted) return;
    // 标题 / 简介改动会改变「未保存」状态、字数与统计，整页重建即可。
    setState(() {});
  }

  /// 当前编辑内容的规范化签名（用于「是否有未保存修改」与已发布对比）。
  ///
  /// 不比较展开状态、校验提示这些纯浏览状态；条目的顺序、安全态、标题与标签
  /// 都计入，保证排序 / 增删 / 标签改动都算未保存修改，改回原样则不算。
  String _signature() => jsonEncode(<String, Object?>{
        'title': _titleController.text,
        'description': _descriptionController.text,
        'rating': _rating.name,
        'permission': _permission.name,
        'tags': _listTags,
        'items': <Map<String, Object?>>[
          for (final EditorItem item in _items)
            <String, Object?>{
              'uid': item.uid,
              'title': item.title,
              'safe': item.safe,
              'labels': item.labels,
            },
        ],
      });

  bool get _dirty => _signature() != _savedSignature;

  /// 当前保存的版本就是已发布版本（且没有新的未保存修改）。
  bool get _isCurrentPublished {
    final String? published = _publishedSignature;
    return _hasPublishedVersion &&
        published != null &&
        published == _savedSignature &&
        !_dirty;
  }

  /// 是否本人编辑：新建 / 默认入口 / 我的清单为 true；详情编辑他人为 false。
  /// 仅本人可改内容分级（他人置灰）与查看「清单权限」区。
  bool get _isOwnerEditing => widget.isCreate || (widget.isOwner ?? true);

  EditorVisibility get _visibility => EditorVisibility(
        rating: _rating,
        totalCount: _items.length,
        safeCount: _items.where((EditorItem item) => item.safe).length,
      );

  String? get _titleError {
    if (!_showValidation || _titleController.text.trim().isNotEmpty) {
      return null;
    }
    return '给清单起个标题，再发布。';
  }

  String? get _itemsError {
    if (!_showValidation || _items.isNotEmpty) return null;
    return '至少添加 1 部作品，才能发布。';
  }

  String get _pageTitle => widget.isCreate ? '新建清单' : '编辑清单';

  String get _primaryLabel {
    if (_isCurrentPublished) return '完成并返回';
    if (_hasPublishedVersion) return '预览并更新';
    return '预览并发布';
  }

  IconData get _primaryIcon {
    if (_isCurrentPublished) return Icons.check_rounded;
    if (_hasPublishedVersion) return Icons.sync_rounded;
    return Icons.publish_outlined;
  }

  /// 底栏上方的一行轻状态：(文案, 图标, 是否主色强调)。
  (String, IconData, bool) get _status {
    if (_dirty) {
      return ('有未保存的修改 · 保存后只留在本机', Icons.edit_outlined, false);
    }
    if (_isCurrentPublished) {
      return (
        '已发布到广场 · 今日剩余 $_remainingQuota / $editorDailyPublishQuota 次',
        Icons.check_circle_outline_rounded,
        true,
      );
    }
    final DateTime? savedAt = _savedAt;
    if (savedAt != null) {
      final String clock = editorFormatClock(savedAt);
      if (_hasPublishedVersion) {
        return ('草稿已保存到本机 · $clock · 本次修改尚未发布', Icons.save_outlined, false);
      }
      return ('草稿已保存到本机 · $clock · 不占发布额度', Icons.save_outlined, false);
    }
    if (widget.isCreate) {
      return ('新草稿 · 保存后只留在本机', Icons.edit_note_rounded, false);
    }
    return ('草稿已载入 · 尚未改动', Icons.edit_note_rounded, false);
  }

  // ───────────────────────────── 轻反馈 ─────────────────────────────

  void _showMessage(String message, {SnackBarAction? action}) {
    if (!mounted) return;
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: const Duration(milliseconds: 2600),
          action: action,
        ),
      );
  }

  void _scrollToTop() {
    if (!_scrollController.hasClients) return;
    _scrollController.animateTo(
      0,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  // ───────────────────────────── 编辑动作 ─────────────────────────────

  void _changeRating(ShareShelf value) {
    if (value == _rating) return;
    setState(() => _rating = value);
  }

  void _changePermission(ShareListPermission value) {
    if (value == _permission) return;
    setState(() => _permission = value);
  }

  /// 清单标签只接受固定词表里的值（最多 12 个，保序去重）；调用方来自选择面板。
  void _changeListTags(List<String> next) {
    final List<String> clean = sanitizePlazaListTags(next);
    if (clean.length == _listTags.length &&
        clean.every((String tag) => _listTags.contains(tag))) {
      return;
    }
    setState(() => _listTags = clean);
  }

  Future<void> _pickListTags() async {
    final List<String>? picked = await showPlazaListTagPickerSheet(
      context,
      selected: _listTags,
    );
    if (!mounted || picked == null) return;
    _changeListTags(picked);
  }

  void _toggleExpandedItem(String uid) {
    setState(() {
      if (!_expandedItemIds.remove(uid)) _expandedItemIds.add(uid);
    });
  }

  int _indexOfUid(String uid) =>
      _items.indexWhere((EditorItem item) => item.uid == uid);

  /// ReorderableListView 的 onReorder：newIndex 是「移除前」的插入位置语义，
  /// 往后拖时需要先减一（header 不参与编号）。
  void _handleReorder(int oldIndex, int newIndex) {
    int target = newIndex;
    if (oldIndex < target) target -= 1;
    if (oldIndex == target) return;
    if (oldIndex < 0 || oldIndex >= _items.length) return;
    setState(() {
      final EditorItem moved = _items.removeAt(oldIndex);
      final int at =
          target < 0 ? 0 : (target > _items.length ? _items.length : target);
      _items.insert(at, moved);
    });
  }

  void _deleteItem(String uid) {
    final int index = _indexOfUid(uid);
    if (index < 0) return;
    final EditorItem removed = _items[index];
    setState(() {
      _items.removeAt(index);
      _expandedItemIds.remove(uid);
    });
    _showMessage(
      '已移除「${removed.title}」',
      action: SnackBarAction(
        label: '撤销',
        onPressed: () => _restoreItem(removed, index),
      ),
    );
  }

  void _restoreItem(EditorItem item, int index) {
    if (!mounted) return;
    if (_items.any((EditorItem existing) => existing.uid == item.uid)) return;
    setState(() {
      final int at =
          index < 0 ? 0 : (index > _items.length ? _items.length : index);
      _items.insert(at, item);
    });
  }

  void _addLabel(String uid, String label) {
    final int index = _indexOfUid(uid);
    if (index < 0) return;
    final EditorItem item = _items[index];
    if (item.labels.length >= editorMaxLabelsPerItem ||
        item.labels.contains(label)) {
      return;
    }
    setState(() {
      _items[index] = item.copyWith(
        labels: <String>[...item.labels, label],
      );
    });
  }

  void _removeLabel(String uid, String label) {
    final int index = _indexOfUid(uid);
    if (index < 0) return;
    final EditorItem item = _items[index];
    if (!item.labels.contains(label)) return;
    setState(() {
      _items[index] = item.copyWith(
        labels: <String>[
          for (final String existing in item.labels)
            if (existing != label) existing,
        ],
      );
    });
  }

  /// 展开卡里的「查看详情」：用当前标题与编辑中的标签拼一份预览清单，
  /// 打开与详情页同一张条目详情 sheet；动作仍走预览占位提示。
  Future<void> _openItemDetail(int index, EditorItem item) async {
    final ShareList? source = widget.initialList;
    final String title = _titleController.text.trim();
    final ShareList previewList = ShareList(
      id: source?.id ?? 'editor-draft',
      title: title.isEmpty ? (source?.title ?? '未命名清单') : title,
      description: _descriptionController.text.trim(),
      author: source?.author ?? SharePlazaMock.currentUser,
      updatedLabel: source?.updatedLabel ?? '刚刚',
      tags: _listTags,
      items: <ShareItem>[
        for (final EditorItem current in _items) current.toShareItem(),
      ],
      type: _rating == ShareShelf.r18
          ? ShareListType.matureOnly
          : ShareListType.allAges,
      permission: _permission,
    );
    final ShareItemDetailAction? action = await showShareItemDetail(
      context,
      list: previewList,
      shelf: _rating,
      index: index,
      item: item.toShareItem(),
    );
    if (!mounted) return;
    if (action == ShareItemDetailAction.viewDetail) {
      _showMessage('预览占位：将打开来源作品详情页');
    } else if (action == ShareItemDetailAction.read) {
      _showMessage('预览占位：将进入阅读页');
    }
  }

  Future<void> _openItemPicker() async {
    if (_publishing) return;
    final Set<String> existingTitles = <String>{
      for (final EditorItem item in _items) item.title,
    };
    final List<ShareItem>? picked = await showEditorPickItemsPage(
      context,
      existingTitles: existingTitles,
    );
    if (!mounted || picked == null || picked.isEmpty) return;
    int added = 0;
    setState(() {
      for (final ShareItem item in picked) {
        if (_items.any((EditorItem existing) => existing.title == item.title)) {
          continue;
        }
        _items.add(EditorItem(uid: '${_nextUid++}', item: item));
        added += 1;
      }
    });
    if (added > 0) {
      _showMessage('已添加 $added 部作品到清单');
    }
  }

  // ───────────────────────────── 草稿保存 ─────────────────────────────

  void _persistDraftLocally() {
    setState(() {
      _savedSignature = _signature();
      _savedAt = DateTime.now();
    });
  }

  /// 保存草稿：只写本地态，不校验「能不能发布」，不占额度、不联网。
  void _handleSaveDraft() {
    if (_publishing || _publishSheetOpen) return;
    if (!_dirty && _savedAt != null) {
      _showMessage('草稿已是最新状态，无需重复保存');
      return;
    }
    _persistDraftLocally();
    _showMessage('草稿已保存到本机 · 不占发布额度');
  }

  // ───────────────────────────── 返回确认 ─────────────────────────────

  Future<void> _handleBackRequest() async {
    if (_leaveSheetOpen || _publishing || _publishSheetOpen) return;
    if (!_dirty) {
      // 没有未保存的修改：直接返回，不弹确认，也不静默保存任何东西。
      Navigator.of(context).pop();
      return;
    }
    _leaveSheetOpen = true;
    final EditorLeaveDecision? decision = await showEditorLeaveConfirmSheet(
      context,
    );
    _leaveSheetOpen = false;
    if (!mounted) return;
    switch (decision) {
      case EditorLeaveDecision.saveDraft:
        _persistDraftLocally();
        Navigator.of(context).pop();
      case EditorLeaveDecision.discard:
        // 不写入任何东西，直接离开；草稿基线仍是上一次保存的版本。
        Navigator.of(context).pop();
      case EditorLeaveDecision.cancel:
      case null:
        break;
    }
  }

  // ───────────────────────────── 发布流程 ─────────────────────────────

  Future<void> _handlePrimaryPressed() async {
    if (_isCurrentPublished) {
      Navigator.of(context).pop();
      return;
    }
    await _handlePublishPressed();
  }

  Future<void> _handlePublishPressed() async {
    if (_publishing || _publishSheetOpen) return;
    final bool noTitle = _titleController.text.trim().isEmpty;
    final bool noItems = _items.isEmpty;
    setState(() => _showValidation = true);
    if (noTitle || noItems) {
      _scrollToTop();
      _showMessage(
        noTitle && noItems
            ? '还差一点：给清单起个标题，并至少添加 1 部作品。'
            : noTitle
                ? '还差一点：给清单起个标题。'
                : '还差一点：至少添加 1 部作品。',
      );
      return;
    }
    if (_remainingQuota <= 0) {
      _showMessage('今日发布额度已用完 · 草稿仍可保存到本机');
      return;
    }
    _publishSheetOpen = true;
    final PublishConfirmRequest request = PublishConfirmRequest(
      title: _titleController.text.trim(),
      visibility: _visibility,
      remainingQuota: _remainingQuota,
      isUpdate: _hasPublishedVersion,
    );
    final PublishSheetOutcome? outcome = await showPublishConfirmSheet(
      context,
      request: request,
      onSubmit: _handlePublishSubmit,
    );
    _publishSheetOpen = false;
    if (!mounted) return;
    if (outcome == null) return;
    if (outcome.requestReturn) {
      Navigator.of(context).pop();
      return;
    }
    if (outcome.failed) {
      _showMessage('发布没有完成，草稿仍保留在本机');
    }
  }

  /// 发布提交（本地模拟）：延迟后成功则扣 1 次额度并把当前内容记为已发布。
  ///
  /// 页面与 sheet 双重防止重复提交：[_publishing] 是页面级守卫；sheet 的
  /// `_submit` 在提交中 / 已成功时也直接返回。失败（含模拟失败）不改动额度、
  /// 发布状态与草稿基线。
  Future<bool> _handlePublishSubmit({
    required bool simulateFailure,
  }) async {
    if (_publishing) return false;
    _publishing = true;
    try {
      await Future<void>.delayed(editorPublishDelay);
      if (!mounted) return false;
      if (simulateFailure) return false;
      if (_remainingQuota <= 0) return false;
      final String signature = _signature();
      final bool wasUpdate = _hasPublishedVersion;
      setState(() {
        _remainingQuota -= 1;
        _hasPublishedVersion = true;
        _lastPublishWasUpdate = wasUpdate;
        _publishedSignature = signature;
        _savedSignature = signature;
        _savedAt = DateTime.now();
      });
      return true;
    } finally {
      _publishing = false;
    }
  }

  // ───────────────────────────── 构建 ─────────────────────────────

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final (String statusText, IconData statusIcon, bool highlight) = _status;

    return PopScope(
      // 始终拦截：有修改先确认；没有修改则直接 pop（不静默保存任何内容）。
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (didPop) return;
        _handleBackRequest();
      },
      child: Scaffold(
        backgroundColor: cs.surface,
        body: SafeArea(
          bottom: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
              child: Column(
                children: <Widget>[
                  _buildTopBar(context),
                  Expanded(
                    child: ReorderableListView.builder(
                      key: const ValueKey<String>('editor-scroll'),
                      scrollController: _scrollController,
                      padding: const EdgeInsets.fromLTRB(16, 2, 16, 28),
                      buildDefaultDragHandles: false,
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      onReorderStart: (_) => FocusScope.of(context).unfocus(),
                      onReorder: _handleReorder,
                      proxyDecorator: (Widget child, int index,
                          Animation<double> animation) {
                        final bool reduceMotion =
                            MediaQuery.maybeDisableAnimationsOf(context) ??
                                false;
                        if (reduceMotion) return child;
                        // 不用默认的 Material 抬升阴影（与主稿「无重阴影」一致），
                        // 仅做很轻的放大来提示「正在被拿起」。
                        return ScaleTransition(
                          scale: Tween<double>(begin: 1, end: 1.02)
                              .animate(animation),
                          child: Material(
                            type: MaterialType.transparency,
                            elevation: 0,
                            child: child,
                          ),
                        );
                      },
                      header: _buildHeader(context),
                      footer: _buildFooter(context),
                      itemCount: _items.length,
                      itemBuilder: (BuildContext context, int index) {
                        final EditorItem item = _items[index];
                        return Padding(
                          key: ValueKey<String>('editor-item-${item.uid}'),
                          padding: const EdgeInsets.only(bottom: 8),
                          child: EditorItemCard(
                            item: item,
                            index: index,
                            total: _items.length,
                            expanded: _expandedItemIds.contains(item.uid),
                            onToggleExpanded: () =>
                                _toggleExpandedItem(item.uid),
                            onDelete: () => _deleteItem(item.uid),
                            onViewDetail: () => _openItemDetail(index, item),
                            onAddLabel: (String label) =>
                                _addLabel(item.uid, label),
                            onRemoveLabel: (String label) =>
                                _removeLabel(item.uid, label),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        bottomNavigationBar: EditorBottomBar(
          statusText: statusText,
          statusIcon: statusIcon,
          statusHighlight: highlight,
          primaryLabel: _primaryLabel,
          primaryIcon: _primaryIcon,
          onPrimary: _handlePrimaryPressed,
          onSaveDraft: _handleSaveDraft,
        ),
      ),
    );
  }

  Widget _buildTopBar(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 0, 4, 0),
      child: SizedBox(
        height: 48,
        child: Row(
          children: <Widget>[
            IconButton(
              key: const ValueKey<String>('editor-back-button'),
              onPressed: _handleBackRequest,
              tooltip: '返回',
              icon: Icon(Icons.arrow_back_rounded, color: cs.onSurface),
            ),
            const SizedBox(width: 2),
            Expanded(
              child: Text(
                _pageTitle,
                key: const ValueKey<String>('editor-page-title'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PlazaType.pageTitle(context),
              ),
            ),
            Tooltip(
              message: '保存草稿到本机，不上传也不发布',
              waitDuration: const Duration(milliseconds: 600),
              child: TextButton(
                key: const ValueKey<String>('editor-save-top'),
                onPressed: _handleSaveDraft,
                style: TextButton.styleFrom(
                  foregroundColor: cs.primary,
                  minimumSize: const Size(48, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  textStyle: PlazaType.action(
                    context,
                    color: cs.primary,
                  ).copyWith(fontSize: 13.5),
                ),
                child: const Text('保存草稿'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const SizedBox(height: 4),
        const EditorLocalDraftBanner(),
        if (_isCurrentPublished) ...<Widget>[
          const SizedBox(height: 10),
          EditorPublishedBanner(
            updated: _lastPublishWasUpdate,
            line: _visibility.publishedLine,
          ),
        ],
        const SizedBox(height: 18),
        const EditorSectionHeader(title: '清单信息', trailing: '标题必填 · 简介可选'),
        const SizedBox(height: 12),
        _buildTitleField(context),
        const SizedBox(height: 14),
        _buildDescriptionField(context),
        const SizedBox(height: 22),
        EditorListTagsSection(
          tags: _listTags,
          onPick: _pickListTags,
        ),
        const SizedBox(height: 22),
        EditorRatingSection(
          rating: _rating,
          onChanged: _changeRating,
          visibility: _visibility,
          enabled: _isOwnerEditing,
        ),
        const SizedBox(height: 22),
        if (_isOwnerEditing) ...<Widget>[
          EditorPermissionSection(
            permission: _permission,
            onChanged: _changePermission,
          ),
          const SizedBox(height: 22),
        ],
        EditorSectionHeader(title: '作品条目', trailing: '共 ${_items.length} 条'),
        const SizedBox(height: 6),
        if (_items.length > 1)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    Icons.drag_indicator_rounded,
                    size: 14,
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    '按住左侧手柄拖动排序。',
                    style: PlazaType.meta(context).copyWith(
                      fontSize: 11.5,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            ),
          ),
        if (_itemsError != null) ...<Widget>[
          const SizedBox(height: 4),
          EditorInlineError(
            key: const ValueKey<String>('editor-items-error'),
            message: _itemsError!,
          ),
          const SizedBox(height: 4),
        ],
        const SizedBox(height: 6),
      ],
    );
  }

  Widget _buildTitleField(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final int count = _titleController.text.runes.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              '清单标题',
              style: PlazaType.itemTitle(context).copyWith(fontSize: 14.5),
            ),
            const SizedBox(width: 6),
            const EditorRequiredBadge(),
            const Spacer(),
            Text(
              '$count / $editorMaxTitleLength',
              key: const ValueKey<String>('editor-title-counter'),
              style: PlazaType.meta(context).copyWith(fontSize: 11),
            ),
          ],
        ),
        const SizedBox(height: 6),
        TextField(
          key: const ValueKey<String>('editor-title-field'),
          controller: _titleController,
          maxLength: editorMaxTitleLength,
          maxLines: 1,
          textInputAction: TextInputAction.next,
          style: PlazaType.body(context).copyWith(
            fontSize: 15.5,
            fontWeight: FontWeight.w600,
            height: 1.35,
            color: cs.onSurface,
          ),
          decoration: editorInputDecoration(
            context,
            hintText: '例如：雨天适合重读的六本旧书',
            errorText: _titleError,
            counterText: '',
          ),
        ),
      ],
    );
  }

  Widget _buildDescriptionField(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final int count = _descriptionController.text.runes.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              '简介',
              style: PlazaType.itemTitle(context).copyWith(fontSize: 14.5),
            ),
            const SizedBox(width: 6),
            const EditorOptionalBadge(),
            const Spacer(),
            Text(
              '$count / $editorMaxDescriptionLength',
              key: const ValueKey<String>('editor-description-counter'),
              style: PlazaType.meta(context).copyWith(fontSize: 11),
            ),
          ],
        ),
        const SizedBox(height: 6),
        TextField(
          key: const ValueKey<String>('editor-description-field'),
          controller: _descriptionController,
          maxLength: editorMaxDescriptionLength,
          minLines: 2,
          maxLines: 4,
          keyboardType: TextInputType.multiline,
          textInputAction: TextInputAction.newline,
          style: PlazaType.body(context).copyWith(
            fontSize: 14.5,
            height: 1.55,
            color: cs.onSurface,
          ),
          decoration: editorInputDecoration(
            context,
            hintText: '一两句话，让来逛的人知道这份清单适合谁。',
            helperText: '选填 · 最多 120 字',
            counterText: '',
          ),
        ),
      ],
    );
  }

  Widget _buildFooter(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (_items.isEmpty) ...<Widget>[
          _buildEmptyItems(context),
          const SizedBox(height: 10),
        ],
        OutlinedButton.icon(
          key: const ValueKey<String>('editor-add-items-button'),
          onPressed: _openItemPicker,
          icon: const Icon(Icons.add_rounded, size: 20),
          label: const Text('添加作品'),
          style: OutlinedButton.styleFrom(
            minimumSize: const Size.fromHeight(48),
            foregroundColor: cs.primary,
            backgroundColor: cs.surfaceContainerLow,
            side: BorderSide(color: cs.outlineVariant),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(PlazaRadius.field),
            ),
            textStyle: PlazaType.action(
              context,
              color: cs.primary,
            ).copyWith(fontSize: 13.5),
          ),
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  Widget _buildEmptyItems(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey<String>('editor-empty-items'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 20),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(PlazaRadius.card),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        children: <Widget>[
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: cs.secondaryContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.library_add_outlined,
              size: 22,
              color: cs.onSecondaryContainer,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            '还没有作品',
            style: PlazaType.itemTitle(context).copyWith(fontSize: 15),
          ),
          const SizedBox(height: 4),
          Text(
            '从本地样例里挑几本加入清单；不会联网，也不会改动你的收藏。',
            textAlign: TextAlign.center,
            style: PlazaType.bodySmall(context).copyWith(
              fontSize: 12.5,
              height: 1.55,
            ),
          ),
        ],
      ),
    );
  }
}
