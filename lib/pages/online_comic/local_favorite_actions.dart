import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:picakeep/components/group_tab_bar.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/components/operation_feedback.dart';

/// Returns true only when the user explicitly chooses the platform action.
Future<bool> choosePlatformFavorite(
    BuildContext context, FavoriteItem item) async {
  final choice = await showModalBottomSheet<bool>(
    context: context,
    builder: (sheetContext) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
            leading: const Icon(Icons.bookmark_add_outlined),
            title: const Text('本地收藏夹'),
            onTap: () => Navigator.pop(sheetContext, false)),
        ListTile(
            leading: const Icon(Icons.cloud_outlined),
            title: const Text('平台收藏'),
            onTap: () => Navigator.pop(sheetContext, true)),
      ]),
    ),
  );
  if (choice == false && context.mounted) {
    await showLocalFavoriteFoldersWithFeedback(context, item);
  }
  return choice == true && context.mounted;
}

bool isLocallyFavorited(FavoriteItem item) =>
    isLocalFavoriteTarget(item.target, item.type);
bool isLocalFavoriteTarget(String target, FavoriteType type) {
  final manager = LocalFavoritesManager();
  return manager.folderNames
      .any((folder) => manager.comicExists(folder, target, type.key));
}

/// 单本收藏对话框。返回 null 表示用户取消（未提交任何改动）。
Future<LocalFavoriteBatchResult?> showLocalFavoriteFolders(
        BuildContext context, FavoriteItem item,
        {List<FavoriteItem> identityAliases = const []}) =>
    showDialog<LocalFavoriteBatchResult>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _LocalFavoriteFolders(
          items: [item], batch: false, identityAliases: identityAliases),
    );

/// 单本入口：显示对话框并在提交后给出提示；用户取消时不提示。
///
/// 对话框使用「暂存 + 提交」语义：勾选只改本地选择状态，点「完成」才写库，
/// 直接关闭对话框视为放弃。因此提示只能由调用方在拿到结果后显示
/// （对话框自身的 SnackBar 会随其销毁而消失）。
Future<void> showLocalFavoriteFoldersWithFeedback(
    BuildContext context, FavoriteItem item,
    {List<FavoriteItem> identityAliases = const []}) async {
  final result = await showLocalFavoriteFolders(context, item,
      identityAliases: identityAliases);
  if (result == null || !context.mounted) return;
  showLocalFavoriteResultFeedback(context, result);
}

void showLocalFavoriteResultFeedback(
        BuildContext context, LocalFavoriteBatchResult result,
        {bool batch = false}) =>
    showOperationFeedback(
        context,
        batch
            ? localFavoriteBatchMessage(result)
            : localFavoriteSingleMessage(result),
        kind: OperationFeedbackKind.localFavorite,
        // 042：新增关系 → 播填充；移除关系 → 只淡出；两者都没有
        //（已存在/失败）→ 不播，保持静态图标。
        favoriteTarget: result.addedRelations > 0
            ? true
            : result.removedRelations > 0
                ? false
                : null,
        status: result.failedRelations > 0
            ? result.addedRelations > 0
                ? OperationFeedbackStatus.partial
                : OperationFeedbackStatus.failed
            : result.alreadyPresentRelations > 0 && result.addedRelations == 0
                ? OperationFeedbackStatus.existing
                : OperationFeedbackStatus.success);

/// 单本收藏提交后的提示文案。
String localFavoriteSingleMessage(LocalFavoriteBatchResult result) {
  if (result.failedRelations > 0) {
    final base = result.addedRelations == 0 ? '收藏操作失败，请重试' : '已添加到本地收藏，部分收藏夹失败';
    // 新建的收藏夹即使收藏失败也已落库，必须让用户知道，
    // 否则收藏夹列表里会"凭空"多出一个空夹而没有任何解释。
    if (result.createdFolders.isNotEmpty) {
      return '$base；已创建 ${result.createdFolders.length} 个收藏夹，未成功添加的空夹已保留';
    }
    return base;
  }
  if (result.addedRelations > 0) {
    return result.removedRelations > 0
        ? '已更新本地收藏（新增 ${result.addedRelations} 项，移除 ${result.removedRelations} 项）'
        : '已添加到本地收藏';
  }
  if (result.alreadyPresentRelations > 0) return '已在本地收藏夹中';
  return result.removedRelations > 0 ? '已取消本地收藏' : '本地收藏没有变化';
}

Future<LocalFavoriteBatchResult?> showAddToLocalFavoriteFolders(
  BuildContext context,
  List<FavoriteItem> items,
) =>
    showDialog<LocalFavoriteBatchResult>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          _LocalFavoriteFolders(items: List.unmodifiable(items), batch: true),
    );

String localFavoriteBatchMessage(LocalFavoriteBatchResult result) {
  String message;
  if (result.failedRelations > 0) {
    message = result.addedRelations == 0 && result.alreadyPresentRelations == 0
        ? '添加失败，未新增收藏，请重试'
        : '已新增 ${result.addedRelations} 项，${result.alreadyPresentRelations} 项已存在，${result.failedRelations} 项失败（项指漫画与收藏夹的关系）';
    final reason =
        result.relations.where((r) => r.error != null).firstOrNull?.error;
    if (reason != null) {
      message += '：${reason.length > 120 ? reason.substring(0, 120) : reason}';
    }
    if (result.createdFolders.isNotEmpty) {
      message += '；已创建 ${result.createdFolders.length} 个收藏夹，未成功添加的空夹已保留';
    }
  } else if (result.addedRelations == 0) {
    message = '所选漫画已在目标收藏夹中';
  } else if (result.alreadyPresentRelations == 0) {
    message = '已添加 ${result.addedComics} 本到本地收藏（${result.folderCount} 个收藏夹）';
  } else {
    message =
        '已新增 ${result.addedRelations} 项收藏，${result.alreadyPresentRelations} 项已存在；涉及 ${result.totalComics} 本漫画';
  }
  return message;
}

class _LocalFavoriteFolders extends StatefulWidget {
  const _LocalFavoriteFolders(
      {required this.items,
      required this.batch,
      this.identityAliases = const []});
  final List<FavoriteItem> items;
  final bool batch;
  final List<FavoriteItem> identityAliases;
  @override
  State<_LocalFavoriteFolders> createState() => _LocalFavoriteFoldersState();
}

class _LocalFavoriteFoldersState extends State<_LocalFavoriteFolders> {
  final _name = TextEditingController();
  final _manager = LocalFavoritesManager();
  final _selected = <String>{};

  /// 待在本次会话新建的夹 → 它要落进哪个组。
  ///
  /// 与 `platform_favorite_panel.dart` 同一模式（`Set` → `Map`）：面板加了分组栏
  /// 之后，"提交时一律进默认组"不再成立，用户在哪个组里新建就应当进哪个组。
  /// value 为 `null` 表示旧 flat 语义（进默认组）。
  final _pending = <String, String?>{};

  /// 本对话框当前选中的分组 id（`GroupTabBar.selectedId`）。
  ///
  /// **两处必须用到它**，否则就是"声明了没用"：
  /// 1. 过滤列表 —— 只列当前组的夹（[_foldersInSelectedGroup]）；
  /// 2. 新建归属 —— `createFolder(name, target, _selectedGroupId)`。
  String? _selectedGroupId;

  /// 进入对话框时的实际收藏状态。提交时以它和 [_selected] 的差异做增删，
  /// 因此勾选本身不写库；单本模式下它同时是 [_selected] 的初值。
  late final Set<String> _initial;

  String? _error;
  bool _busy = false;
  int _completed = 0;
  int _total = 0;
  List<String>? _submittingFolders;

  LocalFavoriteGroupService get _groupService =>
      LocalFavoriteGroupService.instance;

  /// 当前真正生效的组 id：`_selectedGroupId` 不在快照里（首帧未就绪 / 组被删）
  /// 时回落到默认组，与收藏页、面板同一口径。
  String get _effectiveGroupId {
    final wanted = _selectedGroupId;
    final groups = _groupService.groups;
    if (wanted != null && groups.any((g) => g.groupId == wanted)) {
      return wanted;
    }
    return _groupService.defaultGroupId;
  }

  /// 当前组的夹名。组快照未就绪时回落到旧的扁平列表，避免首帧空列表闪一下。
  List<String> _foldersInSelectedGroup() {
    final groups = _groupService.groups;
    if (groups.isEmpty) return _manager.folderNames;
    return [
      for (final folder in _groupService.foldersOf(_effectiveGroupId))
        folder.folderName,
    ];
  }

  /// 当前组的显示名（「将建在 X 分组」用）。
  String _effectiveGroupName() {
    final groups = _groupService.groups;
    final id = _effectiveGroupId;
    for (final group in groups) {
      if (group.groupId == id) return group.displayName;
    }
    return '默认';
  }

  @override
  void initState() {
    super.initState();
    _initial = _favoritedFoldersNow();
    if (!widget.batch) _selected.addAll(_initial);
  }

  Set<String> _favoritedFoldersNow() {
    if (widget.batch) return const <String>{};
    final item = widget.items.single;
    return _manager.folderNames
        .where((folder) => [item, ...widget.identityAliases].any((identity) =>
            _manager.comicExists(folder, identity.target, identity.type.key)))
        .toSet();
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _toggle(String folder, bool selected) {
    setState(() {
      if (selected) {
        _selected.add(folder);
      } else {
        _selected.remove(folder);
      }
      _error = null;
    });
  }

  void _create() {
    final name = _name.text.trim();
    if (name.isEmpty || name.contains('"')) {
      setState(() => _error = name.isEmpty ? '请输入收藏夹名称' : '收藏夹名称不合法');
      return;
    }
    setState(() {
      // 记下"这个待建夹属于当前组"，提交时按它创建。
      if (!_manager.folderNames.contains(name)) {
        _pending[name] = _effectiveGroupId;
      }
      _selected.add(name);
      _name.clear();
      _error = null;
    });
  }

  Future<void> _submit() async {
    if (_busy) return;
    if (widget.batch && _selected.isEmpty) {
      setState(() => _error = '请至少选择一个收藏夹');
      return;
    }

    final items = widget.items;
    final toAdd = _selected.where((f) => !_initial.contains(f)).toList();
    final toRemove = _initial.where((f) => !_selected.contains(f)).toList();

    // 没有任何差异：不写库，直接关闭（调用方收到 null，不弹提示）。
    if (toAdd.isEmpty && toRemove.isEmpty) {
      if (mounted) Navigator.pop(context);
      return;
    }

    // 提交期间把列表钉住：已有夹 + 待新建夹（Map 的键）。
    // 用 `Set` 去重：改造前是 `{...folderNames, ...pending}`，天然去重；
    // 换成列表后若不去重，同名夹会出现两次，进度与结果明细都会重复计数。
    _submittingFolders = <String>{
      ..._manager.folderNames,
      ..._pending.keys,
    }.toList();
    setState(() {
      _busy = true;
      _error = null;
      _completed = 0;
      _total = (toAdd.length + toRemove.length) * items.length;
    });

    final ticket = beginOperationFeedback(context, '正在更新本地收藏…',
        kind: OperationFeedbackKind.localFavorite);
    try {
      // 先执行移除侧。写库是持久完成 Future：逐条 await，失败按夹记账。
      var removed = 0;
      final removalFailures = <String>[];
      for (final folder in toRemove) {
        for (final item in items) {
          try {
            await _manager.deleteComicWithTarget(
                folder, item.target, item.type);
            if (!widget.batch) {
              for (final alias in widget.identityAliases) {
                await _manager.deleteComicWithTarget(
                    folder, alias.target, alias.type);
              }
            }
            // 校验是否真的移除成功：多库合并场景下部分库可能拒绝删除。
            if ([item, if (!widget.batch) ...widget.identityAliases].any(
                (identity) => _manager.comicExists(
                    folder, identity.target, identity.type.key))) {
              removalFailures.add(folder);
            }
          } catch (_) {
            removalFailures.add(folder);
          }
          removed++;
        }
      }
      if (removalFailures.isNotEmpty) {
        // 取消收藏未完全生效：停在对话框内让用户看到并重试，不继续执行添加。
        _submittingFolders = null;
        if (!mounted) return;
        setState(() {
          _busy = false;
          _error = '部分收藏取消失败，请重试';
        });
        ticket.finish('部分收藏取消失败，已取消的关系保留',
            status: OperationFeedbackStatus.partial);
        return;
      }

      // 待新建的收藏夹，交给 addComicsToFolders 统一记账。
      final created = <String>[];
      final failures = <String, String>{};
      for (final folder in toAdd.where(_pending.containsKey)) {
        try {
          if (!_manager.folderNames.contains(folder)) {
            // 按**记录下来的组**创建：对话框可以在任意组里新建夹。
            // `createFolder(name, [target, groupId])` 的 groupId 是第三个
            // 位置参数（`local_favorites_folders.dart:234-244`），不是命名参数。
            await _manager.createFolder(
              folder,
              FavoriteFolderCreateTarget.current,
              _pending[folder],
            );
            created.add(folder);
          }
        } catch (e) {
          failures[folder] = '无法创建「$folder」：$e';
        }
      }

      final result = await _manager.addComicsToFolders(
        toAdd,
        items,
        createdFolders: created,
        folderCreationFailures: failures,
        onProgress: (done, total) {
          if (mounted) {
            setState(() {
              _completed = removed + done;
              _total = removed + total;
            });
          }
        },
      );
      if (mounted) {
        Navigator.pop(
            context,
            LocalFavoriteBatchResult(result.relations,
                createdFolders: result.createdFolders,
                folderCreationFailures: result.folderCreationFailures,
                removedRelations: removed));
      }
    } catch (_) {
      if (mounted) {
        setState(() => _error = '本地收藏保存失败，请重试');
        ticket.finish('本地收藏保存失败，请重试', status: OperationFeedbackStatus.failed);
      }
    } finally {
      ticket.cancel();
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final groups = _groupService.groups;
    final groupId = _effectiveGroupId;

    // 列表 = 当前组的已有夹 + 待在**当前组**新建的夹。
    // pending 按组过滤，否则在 A 组新建的夹会串到 B 组的列表里。
    final folders = _submittingFolders ??
        <String>[
          ..._foldersInSelectedGroup(),
          for (final entry in _pending.entries)
            if (entry.value == groupId &&
                !_manager.folderNames.contains(entry.key))
              entry.key,
        ];
    final media = MediaQuery.of(context);
    final availableHeight =
        media.size.height - media.viewInsets.vertical - media.padding.vertical;
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        resizeToAvoidBottomInset: false,
        body: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _busy ? null : () => Navigator.pop(context),
          child: Center(
              child: GestureDetector(
            onTap: () {},
            child: AlertDialog(
              insetPadding:
                  const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
              constraints: const BoxConstraints(maxWidth: 480),
              title: Text(widget.batch ? '添加到本地收藏' : '本地收藏夹'),
              content: SizedBox(
                width: math.min(400, media.size.width - 80),
                child: ConstrainedBox(
                  // 高度上限兜底：320 × 700 + 1.5 倍字号 + 键盘弹出时，
                  // 分组栏已把内容撑高，没有这层约束会抛
                  // `RenderFlex overflowed by 139 pixels`（实测）。整块内容
                  // 放进 `SingleChildScrollView`，超高时可滚动而不是溢出。
                  constraints: BoxConstraints(
                      maxHeight: math.max(60, availableHeight * .48)),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // ── 分组栏（设计稿 `.dialog .tabbar`：下划线文字页签，可横滑）
                        //
                        // 复用 `lib/components/group_tab_bar.dart` 的 `browse` 态，
                        // 与收藏页 / 收藏面板同一套规格（高 42、宽 = 文字宽 + 左右
                        // 16、选中 3dp 主色下划线）。对话框内容已内缩 16，这里不再
                        // 吃 gutter（设计稿 `.dialog .tabbar { padding: 0 }`），所以
                        // 外面套一层负 padding 抵消组件自带的 16。
                        if (groups.isNotEmpty)
                          GroupTabBar(
                            groups: [
                              for (final group in groups)
                                GroupTabBarItem(
                                  id: group.groupId,
                                  label: group.displayName,
                                ),
                            ],
                            selectedId: groupId,
                            mode: GroupTabBarMode.browse,
                            onSelected: (id) {
                              if (id == _effectiveGroupId) return;
                              setState(() => _selectedGroupId = id);
                            },
                          ),
                        // ── 错误提示放在**列表上方**（固定可见）──────────────────
                        //
                        // 不能放末尾：本内容是 `SingleChildScrollView` 里的 `Column`，
                        // 失败文案一旦在底部就会滚出视口、用户看不到（`_localError`
                        // 在收藏面板踩过同一个坑）。这里紧跟说明文字，失败一定在首屏。
                        if (_error != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 4, bottom: 4),
                            child: Text(
                              _error!,
                              style: theme.textTheme.bodySmall
                                  ?.copyWith(color: scheme.error),
                            ),
                          ),
                        Text(
                          widget.batch
                              ? '已选择 ${widget.items.length} 本漫画，可添加到多个收藏夹'
                              : '勾选收藏夹后点「完成」生效',
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                        // ── 当前组的收藏夹行（与收藏面板同款）────────────────────
                        //
                        // 保留 `CheckboxListTile`：整行浅底靠 `tileColor`、圆形勾点靠
                        // `checkboxShape: CircleBorder()`、行高靠 `dense` +
                        // `visualDensity` —— 与 `platform_favorite_panel.dart` 的
                        // `_LocalFolderRow` 同一处理，两处观感才一致。
                        ConstrainedBox(
                          constraints: BoxConstraints(
                              maxHeight: math.max(60, availableHeight * .42)),
                          child: SingleChildScrollView(
                            child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (folders.isEmpty)
                                    Padding(
                                      padding: const EdgeInsets.symmetric(
                                          vertical: 12),
                                      child: Text(
                                        // 沿用改造前的文案：它是既有约定（
                                        // `test/online_local_favorites_test.dart:125`
                                        // 直接断言这句话），不是本轮可以顺手改的
                                        // 文案。分组语境下它依然成立——当前组为空。
                                        '暂无收藏夹，请先新建',
                                        style: theme.textTheme.bodyMedium
                                            ?.copyWith(
                                                color: scheme.onSurfaceVariant),
                                      ),
                                    ),
                                  for (final folder in folders)
                                    _DialogFolderRow(
                                      folderName: folder,
                                      pending: _pending.containsKey(folder) &&
                                          !_manager.folderNames
                                              .contains(folder),
                                      selected: _selected.contains(folder),
                                      enabled: !_busy,
                                      onChanged: (value) =>
                                          _toggle(folder, value),
                                    ),
                                ]),
                          ),
                        ),
                        // ── 新建区（设计稿 `.dialog__new` 之后的新建路径）────────
                        const SizedBox(height: 4),
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child:
                              Divider(height: 1, color: scheme.outlineVariant),
                        ),
                        Text(
                          '新收藏夹名称',
                          style: theme.textTheme.labelMedium
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                        const SizedBox(height: 6),
                        TextField(
                          controller: _name,
                          enabled: !_busy,
                          decoration: InputDecoration(
                            hintText: '例如：2024 冬 新刊',
                            isDense: true,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        // 归属行：「将建在 X 分组」，X 跟随当前组变化。
                        Row(
                          children: [
                            Icon(Icons.folder_outlined,
                                size: 16, color: scheme.onSurfaceVariant),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text.rich(
                                TextSpan(
                                  children: [
                                    const TextSpan(text: '将建在 '),
                                    TextSpan(
                                      text: _effectiveGroupName(),
                                      style: const TextStyle(
                                          fontWeight: FontWeight.w600),
                                    ),
                                    const TextSpan(text: ' 分组'),
                                  ],
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall
                                    ?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        // 「新建并选中」保持**常驻可点**（不改成"先点开再输入"）：
                        // 设计稿的「新建收藏夹」是入口按钮，但本对话框的既有语义
                        // 是"输名字 + 一次点击即建并选中"，多处测试按文案直接点它
                        // （`online_local_favorites_test.dart`、`local_favorite_batch_test.dart`）。
                        // 改成两段式会打断这条既有路径，收益为零。
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            icon: const Icon(Icons.create_new_folder_outlined),
                            label: const Text('新建并选中'),
                            onPressed: _busy ? null : _create,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              actions: [
                if (_busy) ...[
                  LinearProgressIndicator(
                      value: _total == 0 ? null : _completed / _total),
                  Text('正在处理 $_completed / $_total'),
                ],
                TextButton(
                    onPressed: _busy ? null : () => Navigator.pop(context),
                    child: const Text('取消')),
                FilledButton(
                    onPressed: _busy ? null : _submit,
                    child: Text(widget.batch ? '添加到所选收藏夹' : '完成')),
              ],
            ),
          )),
        ),
      ),
    );
  }
}

class _DialogFolderRow extends StatelessWidget {
  const _DialogFolderRow({
    required this.folderName,
    required this.selected,
    required this.enabled,
    required this.onChanged,
    this.pending = false,
  });

  final String folderName;
  final bool selected;
  final bool enabled;
  final bool pending;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: CheckboxListTile(
        dense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 4),
        visualDensity: VisualDensity.compact,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        tileColor: selected
            ? scheme.primaryContainer.withValues(alpha: 0.5)
            : scheme.surfaceContainerLow,
        checkboxShape: const CircleBorder(),
        controlAffinity: ListTileControlAffinity.leading,
        title: Row(
          children: [
            Icon(
              Icons.folder_outlined,
              size: 18,
              color: selected
                  ? scheme.onPrimaryContainer
                  : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                folderName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color:
                      selected ? scheme.onPrimaryContainer : scheme.onSurface,
                  fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
                ),
              ),
            ),
          ],
        ),
        subtitle: pending
            ? Text(
                '待新建',
                style: theme.textTheme.labelSmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              )
            : null,
        value: selected,
        onChanged: enabled ? (value) => onChanged(value == true) : null,
      ),
    );
  }
}
