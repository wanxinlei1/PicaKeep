/// 分享清单 · 两档去向选择面板（底部浮层）。
///
/// 把手下的「标题行」就是两档主开关：`收藏到本地 | 分享到广场`，直接复用
/// [PlazaSegmentedTabs]（40 高 M3 样式），不是把「收藏夹 / 分组 / 分享」做成
/// 三档。收藏夹与分组筛选只属于左档内部：分组 chips 视觉更轻、字号更小，和
/// 顶部主开关明显不同级。
///
/// * 左档「收藏到本地」：分组筛选（仅筛选，不清空已选）+ 收藏夹复选（8 个样目，
///   含数量胶囊，默认选 1 个）+ 新建收藏夹（先记「待新建」并自动选中）+ 主按钮
///   「添加到 N 个收藏夹」（N = 选中的收藏夹数，0 时禁用）。
/// * 右档「分享到广场」：本地分享清单草稿单选（「新建清单草稿」+ 已有草稿，默认
///   选新建）+ 说明「先存入本地草稿，发布前不会上传」+ 主按钮「下一步：编辑清单」
///   （0 选择禁用；再点一次已选项可取消）。
///
/// 关键不变量：
/// * 只有按下底部确认按钮才会 `pop` 结果；遮罩 / 返回 / 下滑关闭都没有返回值，
///   调用方据此做到「取消不写入」；
/// * 两档各自维护自己的选择：切档不丢左档的收藏夹，也不丢右档的草稿；
/// * 面板不写任何真实数据、不发网络请求；新建的收藏夹只记作「待新建」，
///   取消后不会留下任何东西。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models.dart';
import '../tokens.dart';
import 'plaza_segmented_tabs.dart';

/// 两档去向。左档 = 收藏到本地；右档 = 分享到广场（先落本地草稿）。
enum ShareDestination { localFavorites, plazaDraft }

/// 左档分组筛选项。
@immutable
class ShareFolderGroup {
  const ShareFolderGroup({required this.id, required this.label});

  /// 稳定身份（筛选与高亮以它为准）。
  final String id;

  /// 用户可见的分组名。
  final String label;
}

/// 左档的一个收藏夹样目。
@immutable
class ShareFolderOption {
  const ShareFolderOption({
    required this.name,
    required this.groupId,
    required this.count,
  });

  final String name;
  final String groupId;

  /// 夹内条目数（仅展示用，不参与任何写入判断）。
  final int count;
}

/// 左档分组样目里的「全部」筛选（不属于任何真实分组）。
const String shareFolderAllGroupId = 'all';

/// 左档新建收藏夹默认落到的分组。
const String shareFolderDefaultGroupId = 'default';

/// 右档「待新建清单」选项的稳定 key（真实草稿用 `ShareList.id`）。
const String shareDestinationNewDraftKey = '__new_draft__';

/// 左档分组样目：`全部` + 三个轻量分组。
const List<ShareFolderGroup> shareDestinationGroupSamples = <ShareFolderGroup>[
  ShareFolderGroup(id: shareFolderAllGroupId, label: '全部'),
  ShareFolderGroup(id: shareFolderDefaultGroupId, label: '默认分组'),
  ShareFolderGroup(id: 'author', label: '作者收藏'),
  ShareFolderGroup(id: 'collection', label: '合集收藏'),
];

/// 左档收藏夹样目：8 个（默认分组 3 + 作者收藏 3 + 合集收藏 2）。
const List<ShareFolderOption> shareDestinationFolderSamples =
    <ShareFolderOption>[
  ShareFolderOption(
    name: '想看短篇',
    groupId: shareFolderDefaultGroupId,
    count: 12,
  ),
  ShareFolderOption(
    name: '睡前读物',
    groupId: shareFolderDefaultGroupId,
    count: 8,
  ),
  ShareFolderOption(
    name: '手绘与画集',
    groupId: shareFolderDefaultGroupId,
    count: 5,
  ),
  ShareFolderOption(name: '南屿的雨夜', groupId: 'author', count: 9),
  ShareFolderOption(name: '白川的旅途', groupId: 'author', count: 7),
  ShareFolderOption(name: '林见鹿的午后', groupId: 'author', count: 6),
  ShareFolderOption(name: '雨天书单', groupId: 'collection', count: 14),
  ShareFolderOption(name: '城市散步', groupId: 'collection', count: 11),
];

/// 用户按下确认按钮后产生的去向结果。取消 / 返回 / 下滑关闭不会产生结果。
@immutable
class ShareDestinationResult {
  /// 左档：添加到本地收藏夹（预览不写真实数据）。
  const ShareDestinationResult.local({
    required this.itemCount,
    required this.folderNames,
    this.pendingFolderNames = const <String>[],
  })  : destination = ShareDestination.localFavorites,
        draftId = null,
        draftTitle = null;

  /// 右档：存入本地分享清单草稿（[draftId] 为 null 表示新建草稿，
  /// [draftTitle] 是输入的新清单名；已有草稿时是所选草稿标题）。
  const ShareDestinationResult.plazaDraft({
    required this.itemCount,
    required this.draftId,
    required this.draftTitle,
  })  : destination = ShareDestination.plazaDraft,
        folderNames = const <String>[],
        pendingFolderNames = const <String>[];

  final ShareDestination destination;

  /// 本次要处理的作品数（= 选择页当前已选数）。
  final int itemCount;

  /// 左档：选中的收藏夹（按样目顺序，含待新建）。
  final List<String> folderNames;

  /// 左档：其中属于「待新建」的夹名（确认后才创建；预览里只做展示）。
  final List<String> pendingFolderNames;

  /// 右档：选中的已有草稿 id；null = 待新建清单。
  final String? draftId;

  /// 右档：选中的已有草稿标题；待新建清单时是输入的名称。
  final String? draftTitle;

  /// 右档是否选择了待新建清单。
  bool get isNewDraft =>
      destination == ShareDestination.plazaDraft && draftId == null;
}

/// 打开「两档去向选择」底部浮层。
///
/// [selectedCount] 是选择页当前已选的作品数；[draftLists] 是「我的清单」里的
/// 本地草稿（右档可选）；[onConfirmed] 只在用户按下确认按钮、浮层关闭后调用；
/// 取消 / 返回 / 下滑关闭不会调用，也不会写入任何数据。
Future<void> showShareDestinationSheet(
  BuildContext context, {
  required int selectedCount,
  required ValueChanged<ShareDestinationResult> onConfirmed,
  List<ShareList> draftLists = const <ShareList>[],
  ShareDestination initialDestination = ShareDestination.localFavorites,
}) async {
  final ShareDestinationResult? result =
      await showModalBottomSheet<ShareDestinationResult>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (BuildContext sheetContext) => ShareDestinationSheet(
      selectedCount: selectedCount,
      draftLists: draftLists,
      initialDestination: initialDestination,
    ),
  );
  if (result != null) onConfirmed(result);
}

/// 两档去向面板本体。可独立放进任意底部浮层里测试 / 复用。
class ShareDestinationSheet extends StatefulWidget {
  const ShareDestinationSheet({
    super.key,
    required this.selectedCount,
    this.draftLists = const <ShareList>[],
    this.initialDestination = ShareDestination.localFavorites,
  });

  /// 选择页当前已选的作品数（只读展示，不在本面板里改动）。
  final int selectedCount;

  /// 右档可选的本地草稿样目。
  final List<ShareList> draftLists;

  final ShareDestination initialDestination;

  @override
  State<ShareDestinationSheet> createState() => _ShareDestinationSheetState();
}

class _ShareDestinationSheetState extends State<ShareDestinationSheet> {
  late ShareDestination _destination;

  // ── 左档状态：分组筛选 + 收藏夹选择 + 新建收藏夹 ─────────────────────
  String _groupId = shareFolderAllGroupId;
  final List<ShareFolderOption> _folders =
      List<ShareFolderOption>.of(shareDestinationFolderSamples);
  final Set<String> _selectedFolders = <String>{'想看短篇'};
  final Set<String> _pendingFolders = <String>{};
  final TextEditingController _newFolderController = TextEditingController();
  final FocusNode _newFolderFocus = FocusNode();

  /// 挂在「刚新建 / 刚选中」的那一行上，用于把新行滚进视口。
  final GlobalKey _revealRowKey = GlobalKey();
  String? _revealFolderName;
  String? _folderError;

  // ── 右档状态：草稿单选（null = 还没有选择） ──────────────────────────
  String? _selectedDraftKey;

  // 右档新建清单：位于草稿列表底部；点「新建清单」自动滚下去并聚焦输入框。
  bool _draftCreatorOpen = false;
  final TextEditingController _newDraftController = TextEditingController();
  final FocusNode _newDraftFocus = FocusNode();
  final GlobalKey _newDraftSectionKey = GlobalKey();
  final GlobalKey _revealDraftRowKey = GlobalKey();
  String? _newDraftError;
  String? _pendingDraftName;
  String? _revealDraftKey;

  // 多草稿：超过 5 份时出现搜索；列表限高、内部滚动。
  static const int _draftSearchThreshold = 5;
  final TextEditingController _draftSearchController = TextEditingController();
  String _draftSearchQuery = '';

  @override
  void initState() {
    super.initState();
    _destination = widget.initialDestination;
  }

  @override
  void dispose() {
    _newFolderController.dispose();
    _newFolderFocus.dispose();
    _newDraftController.dispose();
    _newDraftFocus.dispose();
    _draftSearchController.dispose();
    super.dispose();
  }

  bool get _isLocal => _destination == ShareDestination.localFavorites;

  bool get _showDraftSearch => widget.draftLists.length > _draftSearchThreshold;

  List<ShareList> get _visibleDraftLists {
    final String query = _draftSearchQuery.trim().toLowerCase();
    if (!_showDraftSearch || query.isEmpty) return widget.draftLists;
    return <ShareList>[
      for (final ShareList draft in widget.draftLists)
        if (draft.title.toLowerCase().contains(query)) draft,
    ];
  }

  void _clearDraftSearch() {
    _draftSearchController.clear();
    if (_draftSearchQuery.isEmpty) return;
    setState(() => _draftSearchQuery = '');
  }

  List<ShareFolderOption> get _visibleFolders {
    if (_groupId == shareFolderAllGroupId) return _folders;
    return _folders
        .where((ShareFolderOption folder) => folder.groupId == _groupId)
        .toList(growable: false);
  }

  ShareFolderOption? _findFolder(String name) {
    for (final ShareFolderOption folder in _folders) {
      if (folder.name == name) return folder;
    }
    return null;
  }

  /// 切档：只换主开关；两档各自的选择状态都留在 State 里，不丢。
  void _switchDestination(ShareDestination next) {
    if (next == _destination) return;
    // 收起键盘，避免焦点留在切走后的输入框上把浮层顶高。
    FocusScope.of(context).unfocus();
    setState(() => _destination = next);
  }

  void _toggleFolder(String name) {
    setState(() {
      if (!_selectedFolders.remove(name)) _selectedFolders.add(name);
    });
  }

  /// 把「刚新建 / 刚选中」的收藏夹行滚进视口（键盘弹起时尤其需要）。
  void _revealFolder() {
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      if (!mounted) return;
      final BuildContext? rowContext = _revealRowKey.currentContext;
      if (rowContext == null) return;
      Scrollable.ensureVisible(
        rowContext,
        alignment: 0.7,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
      );
    });
  }

  /// 「新建并选中」：先记为待新建并自动勾选；提交确认前不会真的建夹。
  ///
  /// * 空名 / 含英文双引号 → 就地报错，不建；
  /// * 已有同名夹（含待新建）→ 不重复建，直接选中并切到「全部」让它可见；
  /// * 新名字 → 记入待新建、加入「默认分组」并选中；切到「全部」让新行
  ///   （列表最后一行、新建区正上方）可见。
  void _addNewFolder() {
    final String name = _newFolderController.text.trim();
    if (name.isEmpty) {
      setState(() => _folderError = '请输入收藏夹名称');
      return;
    }
    if (name.contains('"')) {
      setState(() => _folderError = '收藏夹名称不能包含英文双引号');
      return;
    }
    final ShareFolderOption? existing = _findFolder(name);
    if (existing != null) {
      setState(() {
        _selectedFolders.add(existing.name);
        _groupId = shareFolderAllGroupId;
        _folderError = null;
        _revealFolderName = existing.name;
      });
      _newFolderController.clear();
      _newFolderFocus.unfocus();
      _revealFolder();
      return;
    }
    setState(() {
      _folders.add(
        ShareFolderOption(
          name: name,
          groupId: shareFolderDefaultGroupId,
          count: 0,
        ),
      );
      _pendingFolders.add(name);
      _selectedFolders.add(name);
      _folderError = null;
      _revealFolderName = name;
      _groupId = shareFolderAllGroupId;
    });
    _newFolderController.clear();
    _newFolderFocus.unfocus();
    _revealFolder();
  }

  /// 右档点选：点未选项 → 选中；再点已选项 → 取消（0 选择，按钮禁用）。
  void _selectDraft(String key) {
    setState(() {
      _selectedDraftKey = _selectedDraftKey == key ? null : key;
    });
  }

  /// 点草稿列表底部的「新建清单」：展开输入区，自动滚到它并聚焦输入框。
  void _openDraftCreator() {
    setState(() {
      _draftCreatorOpen = true;
      _newDraftError = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final BuildContext? section = _newDraftSectionKey.currentContext;
      if (section != null) {
        Scrollable.ensureVisible(
          section,
          alignment: 0.85,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
        );
      }
      _newDraftFocus.requestFocus();
    });
  }

  ShareList? _findDraftByTitle(String title) {
    for (final ShareList draft in widget.draftLists) {
      if (draft.title == title) return draft;
    }
    return null;
  }

  void _revealDraftRow() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final BuildContext? target = _revealDraftRowKey.currentContext;
      if (target == null) return;
      Scrollable.ensureVisible(
        target,
        alignment: 0.7,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
      );
    });
  }

  /// 「新建并选中」：名字先记作待新建；点底栏「保存」时才真正创建。
  void _addOrSelectNewDraft() {
    final String name = _newDraftController.text.trim();
    if (name.isEmpty) {
      setState(() => _newDraftError = '请输入清单名称');
      return;
    }
    if (name.contains('"')) {
      setState(() => _newDraftError = '清单名称不能包含英文双引号');
      return;
    }
    final ShareList? existing = _findDraftByTitle(name);
    if (existing != null) {
      setState(() {
        _selectedDraftKey = existing.id;
        _draftCreatorOpen = false;
        _newDraftError = null;
        _revealDraftKey = existing.id;
        _draftSearchQuery = '';
      });
      _draftSearchController.clear();
      _newDraftController.clear();
      _newDraftFocus.unfocus();
      _revealDraftRow();
      return;
    }
    setState(() {
      _pendingDraftName = name;
      _selectedDraftKey = shareDestinationNewDraftKey;
      _draftCreatorOpen = false;
      _newDraftError = null;
      _revealDraftKey = shareDestinationNewDraftKey;
      _draftSearchQuery = '';
    });
    _draftSearchController.clear();
    _newDraftController.clear();
    _newDraftFocus.unfocus();
    _revealDraftRow();
  }

  void _cancelDraftCreator() {
    setState(() {
      _draftCreatorOpen = false;
      _newDraftError = null;
    });
    _newDraftFocus.unfocus();
  }

  /// 左档确认：按样目顺序回传选中的收藏夹（含待新建）。预览不写真实数据。
  void _confirmLocal() {
    if (_selectedFolders.isEmpty) return;
    final List<String> ordered = <String>[
      for (final ShareFolderOption folder in _folders)
        if (_selectedFolders.contains(folder.name)) folder.name,
    ];
    Navigator.of(context).pop(
      ShareDestinationResult.local(
        itemCount: widget.selectedCount,
        folderNames: List<String>.unmodifiable(ordered),
        pendingFolderNames: List<String>.unmodifiable(<String>[
          for (final String name in ordered)
            if (_pendingFolders.contains(name)) name,
        ]),
      ),
    );
  }

  /// 右档确认（保存）：回传选中的已有草稿，或待新建清单（id=null + 名称）。
  void _confirmPlaza() {
    final String? key = _selectedDraftKey;
    if (key == null) return;
    if (key == shareDestinationNewDraftKey) {
      final String name = _pendingDraftName?.trim() ?? '';
      if (name.isEmpty) return;
      Navigator.of(context).pop(
        ShareDestinationResult.plazaDraft(
          itemCount: widget.selectedCount,
          draftId: null,
          draftTitle: name,
        ),
      );
      return;
    }
    for (final ShareList draft in widget.draftLists) {
      if (draft.id == key) {
        Navigator.of(context).pop(
          ShareDestinationResult.plazaDraft(
            itemCount: widget.selectedCount,
            draftId: draft.id,
            draftTitle: draft.title,
          ),
        );
        return;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    final MediaQueryData mq = MediaQuery.of(context);
    final double availableHeight = mq.size.height - mq.viewInsets.bottom;
    final double maxSheetHeight = (availableHeight * 0.92).clamp(240.0, 860.0);

    return AnimatedPadding(
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOutCubic,
      padding: EdgeInsets.only(bottom: mq.viewInsets.bottom),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxSheetHeight),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              // ── 把手：36 × 4，全圆角 ─────────────────────────────────
              const SizedBox(height: 8),
              Container(
                key: const ValueKey<String>('share-dest-handle'),
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: cs.outlineVariant,
                  borderRadius: BorderRadius.circular(PlazaRadius.pill),
                ),
              ),
              const SizedBox(height: 2),

              // ── 标题行 = 两档主开关（不是三档） ──────────────────────
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: PlazaSegmentedTabs<ShareDestination>(
                  segments: const <PlazaSegment<ShareDestination>>[
                    PlazaSegment<ShareDestination>(
                      value: ShareDestination.localFavorites,
                      label: '收藏到本地',
                      key: ValueKey<String>('share-dest-tab-local'),
                    ),
                    PlazaSegment<ShareDestination>(
                      value: ShareDestination.plazaDraft,
                      label: '分享到广场',
                      key: ValueKey<String>('share-dest-tab-plaza'),
                    ),
                  ],
                  selected: _destination,
                  onChanged: _switchDestination,
                  semanticGroupLabel: '选择这些作品的去向',
                ),
              ),

              // ── 已选数（切档保留）+ 当前档提示 ───────────────────────
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: cs.secondaryContainer,
                            borderRadius:
                                BorderRadius.circular(PlazaRadius.pill),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Icon(
                                Icons.check_circle_outline_rounded,
                                size: 14,
                                color: cs.onSecondaryContainer,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                '已选 ${widget.selectedCount} 本',
                                maxLines: 1,
                                style: PlazaType.meta(
                                  context,
                                  color: cs.onSecondaryContainer,
                                  fontWeight: FontWeight.w600,
                                ).copyWith(fontSize: 11.5),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Wrap(
                            spacing: 4,
                            runSpacing: 1,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: <Widget>[
                              Text(
                                _isLocal ? '选择要放进的收藏夹' : '选择或新建一份本地草稿',
                                style: PlazaType.meta(context)
                                    .copyWith(fontSize: 11.5),
                              ),
                              if (!_isLocal)
                                Text(
                                  '· 仅保存到本地草稿清单',
                                  key: const ValueKey<String>(
                                    'share-dest-local-only-note',
                                  ),
                                  style: PlazaType.meta(context)
                                      .copyWith(fontSize: 11.5),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    if (_isLocal) ...<Widget>[
                      const SizedBox(height: 6),
                      Text(
                        '点收藏夹选择，取消不会改动任何收藏。',
                        style: PlazaType.bodySmall(context).copyWith(
                          fontSize: 12.5,
                          height: 1.5,
                        ),
                      ),
                    ],
                  ],
                ),
              ),

              // ── 当前档内容（可滚，键盘弹起时也不溢出） ───────────────
              Flexible(
                child: SingleChildScrollView(
                  key: const ValueKey<String>('share-dest-scroll'),
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                  child: _isLocal
                      ? _buildLocalContent(theme, cs)
                      : _buildPlazaContent(theme, cs),
                ),
              ),

              // ── 底部主按钮（随档变化） ───────────────────────────────
              Divider(height: 1, color: cs.outlineVariant),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                child: _buildPrimaryButton(),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ───────────────────────── 左档：收藏到本地 ─────────────────────────

  Widget _buildLocalContent(ThemeData theme, ColorScheme cs) {
    final List<ShareFolderOption> visible = _visibleFolders;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // 轻量分组筛选：字号更小、无滑块、视觉明显低一级；只筛选不清空已选。
        Row(
          children: <Widget>[
            Text(
              '按分组查看',
              style: PlazaType.eyebrow(
                context,
                color: cs.onSurfaceVariant,
              ),
            ),
            const Spacer(),
            Text(
              '仅筛选，不会清空已选',
              maxLines: 1,
              style: PlazaType.meta(context).copyWith(fontSize: 10.5),
            ),
          ],
        ),
        const SizedBox(height: 2),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.none,
          child: Row(
            children: <Widget>[
              for (int i = 0;
                  i < shareDestinationGroupSamples.length;
                  i++) ...<Widget>[
                if (i > 0) const SizedBox(width: 6),
                _GroupFilterChip(
                  key: ValueKey<String>(
                    'share-dest-group-${shareDestinationGroupSamples[i].id}',
                  ),
                  label: shareDestinationGroupSamples[i].label,
                  selected: _groupId == shareDestinationGroupSamples[i].id,
                  onTap: () => setState(
                    () => _groupId = shareDestinationGroupSamples[i].id,
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 4),

        // 收藏夹复选列表（纸面卡片 + 细描边）。
        Material(
          color: cs.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: cs.outlineVariant),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: <Widget>[
              for (int i = 0; i < visible.length; i++) ...<Widget>[
                if (i > 0)
                  Divider(
                    height: 1,
                    thickness: 0.7,
                    indent: 12,
                    endIndent: 12,
                    color: cs.outlineVariant.withValues(alpha: 0.7),
                  ),
                _FolderRow(
                  option: visible[i],
                  selected: _selectedFolders.contains(visible[i].name),
                  pending: _pendingFolders.contains(visible[i].name),
                  rowKey: visible[i].name == _revealFolderName
                      ? _revealRowKey
                      : null,
                  onTap: () => _toggleFolder(visible[i].name),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),

        // 新建收藏夹：输入 + 新建并选中（先记待新建，确认后才会创建）。
        _buildNewFolderSection(theme, cs),
      ],
    );
  }

  Widget _buildNewFolderSection(ThemeData theme, ColorScheme cs) {
    final String? revealName = _revealFolderName;
    final bool showPendingHint =
        revealName != null && _pendingFolders.contains(revealName);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Icon(
              Icons.create_new_folder_outlined,
              size: 15,
              color: cs.onSurfaceVariant,
            ),
            const SizedBox(width: 5),
            Text(
              '新建收藏夹',
              style: PlazaType.meta(
                context,
                color: cs.onSurface,
                fontWeight: FontWeight.w600,
              ).copyWith(fontSize: 12.5),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '确认后才会创建',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PlazaType.meta(context).copyWith(fontSize: 10.5),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        TextField(
          key: const ValueKey<String>('share-dest-new-folder-field'),
          controller: _newFolderController,
          focusNode: _newFolderFocus,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _addNewFolder(),
          onChanged: (_) {
            if (_folderError != null) {
              setState(() => _folderError = null);
            }
          },
          inputFormatters: <TextInputFormatter>[
            LengthLimitingTextInputFormatter(16),
          ],
          style: PlazaType.body(context).copyWith(
            fontSize: 14,
            height: 1.3,
          ),
          cursorColor: cs.primary,
          decoration: InputDecoration(
            hintText: '例如：冬夜书单',
            isDense: true,
            filled: true,
            fillColor: cs.surface,
            hintStyle: PlazaType.bodySmall(context).copyWith(
              fontSize: 13,
            ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 14,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(PlazaRadius.field),
              borderSide: BorderSide(color: cs.outlineVariant),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(PlazaRadius.field),
              borderSide: BorderSide(color: cs.outlineVariant),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(PlazaRadius.field),
              borderSide: BorderSide(color: cs.primary, width: 1.4),
            ),
            errorBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(PlazaRadius.field),
              borderSide: BorderSide(color: cs.error),
            ),
            focusedErrorBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(PlazaRadius.field),
              borderSide: BorderSide(color: cs.error, width: 1.4),
            ),
            errorText: _folderError,
            errorMaxLines: 2,
            errorStyle: PlazaType.meta(context, color: cs.error).copyWith(
              fontSize: 11,
            ),
            suffixIcon: _buildInlineCreateButton(
              keyName: 'share-dest-create-folder',
              onPressed: _addNewFolder,
            ),
            suffixIconConstraints: const BoxConstraints(
              minHeight: 48,
              minWidth: 0,
            ),
          ),
        ),
        if (showPendingHint)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(top: 1.5),
                  child: Icon(
                    Icons.check_circle_outline_rounded,
                    size: 13,
                    color: cs.primary,
                  ),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    '「$revealName」已加入待新建，确认后才会创建',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: PlazaType.meta(
                      context,
                      color: cs.onSurfaceVariant,
                    ).copyWith(fontSize: 11.5),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  // ───────────────────────── 右档：分享到广场 ─────────────────────────

  Widget _buildPlazaContent(ThemeData theme, ColorScheme cs) {
    final String? pendingDraftName = _pendingDraftName;
    final List<ShareList> visibleDrafts = _visibleDraftLists;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              '本地分享清单草稿',
              style: PlazaType.eyebrow(
                context,
                color: cs.onSurfaceVariant,
              ),
            ),
            const Spacer(),
            Text(
              _showDraftSearch
                  ? '共 ${widget.draftLists.length} 份 · 单选'
                  : '单选 · 再点一次取消',
              maxLines: 1,
              style: PlazaType.meta(context).copyWith(fontSize: 10.5),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (_showDraftSearch) ...<Widget>[
          TextField(
            key: const ValueKey<String>('share-dest-draft-search'),
            controller: _draftSearchController,
            onChanged: (String value) =>
                setState(() => _draftSearchQuery = value),
            textInputAction: TextInputAction.search,
            style: PlazaType.body(context).copyWith(
              fontSize: 13.5,
              height: 1.3,
            ),
            cursorColor: cs.primary,
            decoration: InputDecoration(
              hintText: '搜索草稿名称',
              isDense: true,
              filled: true,
              fillColor: cs.surface,
              prefixIcon: Icon(
                Icons.search_rounded,
                size: 18,
                color: cs.onSurfaceVariant,
              ),
              prefixIconConstraints: const BoxConstraints(
                minHeight: 40,
                minWidth: 36,
              ),
              suffixIcon: _draftSearchQuery.isEmpty
                  ? null
                  : IconButton(
                      key: const ValueKey<String>(
                        'share-dest-draft-search-clear',
                      ),
                      tooltip: '清空搜索',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 40,
                        minHeight: 40,
                      ),
                      onPressed: _clearDraftSearch,
                      icon: Icon(
                        Icons.close_rounded,
                        size: 18,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
              suffixIconConstraints: const BoxConstraints(
                minHeight: 40,
                minWidth: 0,
              ),
              hintStyle: PlazaType.bodySmall(context).copyWith(
                fontSize: 12.5,
              ),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 10,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(PlazaRadius.field),
                borderSide: BorderSide(color: cs.outlineVariant),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(PlazaRadius.field),
                borderSide: BorderSide(color: cs.outlineVariant),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(PlazaRadius.field),
                borderSide: BorderSide(color: cs.primary, width: 1.4),
              ),
            ),
          ),
          const SizedBox(height: 6),
        ],
        Material(
          color: cs.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: cs.outlineVariant),
          ),
          clipBehavior: Clip.antiAlias,
          child: _buildDraftListBody(cs, visibleDrafts, pendingDraftName),
        ),
        const SizedBox(height: 12),
        _buildDraftCreator(theme, cs),
      ],
    );
  }

  /// 右档草稿列表体：少草稿时保持原样；多草稿时限高约 5 行、内部滚动；
  /// 搜索无结果时给明确空态；待新建行始终跟随在列表末尾。
  Widget _buildDraftListBody(
    ColorScheme cs,
    List<ShareList> visibleDrafts,
    String? pendingDraftName,
  ) {
    final bool hasAnyDraft =
        widget.draftLists.isNotEmpty || pendingDraftName != null;
    if (!hasAnyDraft) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 20),
        child: Column(
          children: <Widget>[
            Icon(
              Icons.folder_off_outlined,
              size: 24,
              color: cs.onSurfaceVariant,
            ),
            const SizedBox(height: 6),
            Text(
              '还没有本地清单草稿',
              key: const ValueKey<String>('share-dest-draft-empty'),
              style: PlazaType.itemTitle(context).copyWith(
                fontSize: 13.5,
                fontWeight: FontWeight.w500,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              '点下方「新建清单」起一份。',
              style: PlazaType.meta(context).copyWith(fontSize: 11.5),
            ),
          ],
        ),
      );
    }
    if (visibleDrafts.isEmpty &&
        pendingDraftName == null &&
        _draftSearchQuery.trim().isNotEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 20),
        child: Column(
          children: <Widget>[
            Icon(
              Icons.search_off_rounded,
              size: 24,
              color: cs.onSurfaceVariant,
            ),
            const SizedBox(height: 6),
            Text(
              '没有找到匹配的草稿',
              key: const ValueKey<String>('share-dest-draft-search-empty'),
              style: PlazaType.itemTitle(context).copyWith(
                fontSize: 13.5,
                fontWeight: FontWeight.w500,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              '换个关键词，或点下方「新建清单」起一份。',
              textAlign: TextAlign.center,
              style: PlazaType.meta(context).copyWith(fontSize: 11.5),
            ),
          ],
        ),
      );
    }
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 336),
      child: SingleChildScrollView(
        key: const ValueKey<String>('share-dest-draft-list-scroll'),
        primary: false,
        physics: const ClampingScrollPhysics(),
        child: Column(
          children: <Widget>[
            for (int i = 0; i < visibleDrafts.length; i++) ...<Widget>[
              if (i > 0)
                Divider(
                  height: 1,
                  thickness: 0.7,
                  indent: 12,
                  endIndent: 12,
                  color: cs.outlineVariant.withValues(alpha: 0.7),
                ),
              _DraftOptionRow(
                key: _revealDraftKey == visibleDrafts[i].id
                    ? _revealDraftRowKey
                    : null,
                optionKey: 'share-dest-draft-${visibleDrafts[i].id}',
                icon: Icons.description_outlined,
                title: visibleDrafts[i].title,
                subtitle: '${visibleDrafts[i].totalCount} 条 · '
                    '${visibleDrafts[i].updatedLabel} 保存',
                selected: _selectedDraftKey == visibleDrafts[i].id,
                onTap: () => _selectDraft(visibleDrafts[i].id),
              ),
            ],
            if (pendingDraftName != null) ...<Widget>[
              if (visibleDrafts.isNotEmpty)
                Divider(
                  height: 1,
                  thickness: 0.7,
                  indent: 12,
                  endIndent: 12,
                  color: cs.outlineVariant.withValues(alpha: 0.7),
                ),
              _DraftOptionRow(
                key: _revealDraftKey == shareDestinationNewDraftKey
                    ? _revealDraftRowKey
                    : null,
                optionKey: 'share-dest-draft-new',
                icon: Icons.note_add_outlined,
                title: pendingDraftName,
                subtitle: '将新建 · 保存后创建',
                selected: _selectedDraftKey == shareDestinationNewDraftKey,
                onTap: () => _selectDraft(shareDestinationNewDraftKey),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDraftCreator(ThemeData theme, ColorScheme cs) {
    if (!_draftCreatorOpen) return const SizedBox.shrink();
    return Container(
      key: _newDraftSectionKey,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.primary.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.note_add_outlined,
                size: 15,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(width: 5),
              Text(
                '新建清单',
                style: PlazaType.meta(
                  context,
                  color: cs.onSurface,
                  fontWeight: FontWeight.w600,
                ).copyWith(fontSize: 12.5),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '将保存到「我的清单 · 草稿」',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.meta(context).copyWith(fontSize: 10.5),
                ),
              ),
              IconButton(
                key: const ValueKey<String>('share-dest-cancel-new-draft'),
                tooltip: '收起新建清单',
                onPressed: _cancelDraftCreator,
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  Icons.close_rounded,
                  size: 18,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
          TextField(
            key: const ValueKey<String>('share-dest-new-draft-field'),
            controller: _newDraftController,
            focusNode: _newDraftFocus,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _addOrSelectNewDraft(),
            onChanged: (_) {
              if (_newDraftError != null) {
                setState(() => _newDraftError = null);
              }
            },
            inputFormatters: <TextInputFormatter>[
              LengthLimitingTextInputFormatter(20),
            ],
            style: PlazaType.body(context).copyWith(
              fontSize: 14,
              height: 1.3,
            ),
            cursorColor: cs.primary,
            decoration: InputDecoration(
              hintText: '例如：周末书单',
              isDense: true,
              filled: true,
              fillColor: cs.surface,
              hintStyle: PlazaType.bodySmall(context).copyWith(fontSize: 13),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 14,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(PlazaRadius.field),
                borderSide: BorderSide(color: cs.outlineVariant),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(PlazaRadius.field),
                borderSide: BorderSide(color: cs.outlineVariant),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(PlazaRadius.field),
                borderSide: BorderSide(color: cs.primary, width: 1.4),
              ),
              errorBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(PlazaRadius.field),
                borderSide: BorderSide(color: cs.error),
              ),
              focusedErrorBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(PlazaRadius.field),
                borderSide: BorderSide(color: cs.error, width: 1.4),
              ),
              errorText: _newDraftError,
              errorMaxLines: 2,
              errorStyle: PlazaType.meta(context, color: cs.error).copyWith(
                fontSize: 11,
              ),
              suffixIcon: _buildInlineCreateButton(
                keyName: 'share-dest-create-draft',
                onPressed: _addOrSelectNewDraft,
              ),
              suffixIconConstraints: const BoxConstraints(
                minHeight: 48,
                minWidth: 0,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 输入框右端的两行文字操作（新建 / 并选中）：小字号（11.5）+ 收窄行高，
  /// 纯主色文字，不套胶囊/描边。
  Widget _buildInlineCreateButton({
    required String keyName,
    required VoidCallback onPressed,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: 2),
      child: TextButton(
        key: ValueKey<String>(keyName),
        onPressed: onPressed,
        style: TextButton.styleFrom(
          minimumSize: const Size(0, 40),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          foregroundColor: Theme.of(context).colorScheme.primary,
        ),
        child: const Text(
          '新建\n并选中',
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w700,
            height: 1.18,
          ),
        ),
      ),
    );
  }

  // ───────────────────────────── 底部主按钮 ─────────────────────────────

  Widget _buildPrimaryButton() {
    if (_isLocal) {
      return SizedBox(
        width: double.infinity,
        height: 54,
        child: FilledButton.icon(
          key: const ValueKey<String>('share-dest-confirm-local'),
          onPressed: _selectedFolders.isEmpty ? null : _confirmLocal,
          icon: const Icon(Icons.bookmark_add_outlined, size: 19),
          label: Text('添加到 ${_selectedFolders.length} 个收藏夹'),
          style: FilledButton.styleFrom(
            minimumSize: const Size.fromHeight(54),
          ),
        ),
      );
    }
    return Row(
      children: <Widget>[
        Expanded(
          flex: 1,
          child: SizedBox(
            height: 54,
            child: FilledButton.tonalIcon(
              key: const ValueKey<String>('share-dest-new-draft-button'),
              onPressed: _openDraftCreator,
              icon: const Icon(Icons.add_rounded, size: 16),
              label: const Text(
                '新建清单',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 54),
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          flex: 2,
          child: SizedBox(
            height: 54,
            child: FilledButton.icon(
              key: const ValueKey<String>('share-dest-confirm-plaza'),
              onPressed: _selectedDraftKey == null ? null : _confirmPlaza,
              icon: const Icon(Icons.save_outlined, size: 18),
              label: const Text('保存'),
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(54),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

// ───────────────────────────── 左档子组件 ─────────────────────────────

/// 轻量分组筛选 chip：48 高可点区，视觉胶囊只有约 30 高；不与顶部主开关同级。
class _GroupFilterChip extends StatelessWidget {
  const _GroupFilterChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      label: '分组筛选：$label',
      onTap: onTap,
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(PlazaRadius.pill),
        child: SizedBox(
          height: 48,
          child: Center(
            widthFactor: 1,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              curve: Curves.easeOutCubic,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: selected ? cs.secondaryContainer : cs.surface,
                borderRadius: BorderRadius.circular(PlazaRadius.pill),
                border: Border.all(
                  color: selected
                      ? cs.secondaryContainer
                      : cs.outlineVariant.withValues(alpha: 0.9),
                ),
              ),
              child: Text(
                label,
                maxLines: 1,
                style: PlazaType.tag(
                  context,
                  color:
                      selected ? cs.onSecondaryContainer : cs.onSurfaceVariant,
                ).copyWith(
                  fontSize: 12.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 一行收藏夹：文件夹图标 + 名称 + 数量胶囊 + 方形勾选标记。
class _FolderRow extends StatelessWidget {
  const _FolderRow({
    required this.option,
    required this.selected,
    required this.pending,
    required this.onTap,
    this.rowKey,
  });

  final ShareFolderOption option;
  final bool selected;
  final bool pending;
  final VoidCallback onTap;

  /// 仅「刚新建 / 刚选中」的那一行挂 GlobalKey，用于滚动到它。
  final Key? rowKey;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final String countLabel = pending ? '待新建' : '${option.count} 本';
    return Semantics(
      key: ValueKey<String>('share-dest-folder-${option.name}'),
      button: true,
      selected: selected,
      label: '收藏夹：${option.name}，$countLabel',
      hint: selected ? '已选中，点按取消' : '点按选择',
      onTap: onTap,
      excludeSemantics: true,
      child: InkWell(
        key: rowKey,
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 52),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: <Widget>[
                Icon(
                  selected ? Icons.folder_rounded : Icons.folder_outlined,
                  size: 20,
                  color: selected ? cs.primary : cs.onSurfaceVariant,
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    option.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: PlazaType.itemTitle(context).copyWith(
                      fontSize: 14,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                      color: cs.onSurface,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: pending
                        ? cs.secondaryContainer
                        : (selected
                            ? cs.primaryContainer
                            : cs.surfaceContainerHighest),
                    borderRadius: BorderRadius.circular(PlazaRadius.pill),
                  ),
                  child: Text(
                    countLabel,
                    maxLines: 1,
                    style: PlazaType.meta(
                      context,
                      color: pending
                          ? cs.onSecondaryContainer
                          : (selected
                              ? cs.onPrimaryContainer
                              : cs.onSurfaceVariant),
                      fontWeight: FontWeight.w600,
                    ).copyWith(fontSize: 11, height: 1.2),
                  ),
                ),
                const SizedBox(width: 9),
                _CheckSquare(selected: selected),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 方形勾选标记（22×22）：选中 = primary 实心 + 对勾；未选 = 纸面 + 细描边。
class _CheckSquare extends StatelessWidget {
  const _CheckSquare({required this.selected});

  final bool selected;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        color: selected ? cs.primary : cs.surface,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(
          color: selected ? cs.primary : cs.outline,
          width: 1.3,
        ),
      ),
      child: selected
          ? Icon(Icons.check_rounded, size: 16, color: cs.onPrimary)
          : null,
    );
  }
}

// ───────────────────────────── 右档子组件 ─────────────────────────────

/// 一行草稿选项：图标块 + 标题/说明 + 圆形单选标记。
class _DraftOptionRow extends StatelessWidget {
  const _DraftOptionRow({
    super.key,
    required this.optionKey,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final String optionKey;
  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Semantics(
      key: ValueKey<String>(optionKey),
      button: true,
      selected: selected,
      label: '$title，$subtitle',
      hint: selected ? '已选中，再点一次取消选择' : '点按选择',
      onTap: onTap,
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: <Widget>[
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: selected
                        ? cs.primaryContainer
                        : cs.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    icon,
                    size: 18,
                    color:
                        selected ? cs.onPrimaryContainer : cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: PlazaType.itemTitle(context).copyWith(
                          fontSize: 14,
                          fontWeight:
                              selected ? FontWeight.w700 : FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: PlazaType.meta(context).copyWith(fontSize: 11.5),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                _RadioMark(selected: selected),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 圆形单选标记（22×22）：选中 = primary 实心 + 对勾；未选 = 纸面 + 细描边。
class _RadioMark extends StatelessWidget {
  const _RadioMark({required this.selected});

  final bool selected;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        color: selected ? cs.primary : cs.surface,
        shape: BoxShape.circle,
        border: Border.all(
          color: selected ? cs.primary : cs.outline,
          width: 1.3,
        ),
      ),
      child: selected
          ? Icon(Icons.check_rounded, size: 15, color: cs.onPrimary)
          : null,
    );
  }
}
