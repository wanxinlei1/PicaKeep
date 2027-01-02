import 'dart:async';

import 'package:flutter/material.dart';
import 'package:picakeep/components/operation_feedback.dart';

import 'plaza_entry.dart';
import 'plaza_store.dart';
import 'tokens.dart';

/// 仅在按下「保存」时返回。`localId != null` 表示存入已有草稿，
/// 否则 `newTitle` 表示先新建本地草稿再存入。弹层返回 null 代表取消。
class PlazaDraftChoice {
  const PlazaDraftChoice({this.localId, this.newTitle});

  final String? localId;
  final String? newTitle;
}

/// 每次打开选择器使用一个独立实例，切换到分享档才读取草稿。
/// 左侧收藏流程不会初始化广场数据库；取消、返回、切档均不写入草稿。
class PlazaDestination {
  PlazaDestination(
    Iterable<PlazaJson> items, {
    PlazaStore? store,
    this.onConfirm,
  })  : entries = List.unmodifiable(items),
        _store = store ?? PlazaStore.instance;

  final List<PlazaJson> entries;
  final PlazaStore _store;
  final Future<void> Function(
    BuildContext context,
    String? localId,
    List<PlazaJson> entries,
  )? onConfirm;

  late final Future<List<PlazaJson>> _drafts = _store.drafts();
  bool _confirmed = false;
  bool get confirmed => _confirmed;

  /// 保存到已有或待新建本地草稿（不再自动跳编辑器），并后台尝试补全在线元信息。
  Future<void> edit(BuildContext context, PlazaDraftChoice choice) async {
    _confirmed = true;
    final handler = onConfirm;
    if (handler != null) {
      if (!context.mounted) return;
      await handler(context, choice.localId, entries);
      return;
    }

    final created = choice.localId == null;
    try {
      final draft = created
          ? (emptyDraft()..['title'] = (choice.newTitle ?? '').trim())
          : _store.read(choice.localId!);
      if (draft == null) {
        if (context.mounted) {
          showOperationFeedback(
            context,
            '所选草稿已删除，请重新选择',
            kind: OperationFeedbackKind.localFavorite,
            status: OperationFeedbackStatus.failed,
          );
        }
        return;
      }
      addPlazaEntries(draft, entries);
      _store.save(draft);
      final savedId = draft['localId']?.toString() ?? '';
      final rawTitle = draft['title']?.toString().trim() ?? '';
      final label = rawTitle.isEmpty ? '未命名清单' : rawTitle;
      if (savedId.isNotEmpty) {
        unawaited(enrichSavedPlazaDraft(_store, savedId));
      }
      if (context.mounted) {
        showOperationFeedback(
          context,
          created ? '已保存到新清单「$label」' : '已保存到本地草稿「$label」',
          kind: OperationFeedbackKind.localFavorite,
          status: OperationFeedbackStatus.success,
        );
      }
    } on FormatException catch (e) {
      if (context.mounted) {
        showOperationFeedback(
          context,
          e.message,
          kind: OperationFeedbackKind.localFavorite,
          status: OperationFeedbackStatus.failed,
        );
      }
    } catch (_) {
      if (context.mounted) {
        showOperationFeedback(
          context,
          '保存草稿失败，请稍后重试',
          kind: OperationFeedbackKind.localFavorite,
          status: OperationFeedbackStatus.failed,
        );
      }
    }
  }
}

/// 跨「收藏到本地 / 分享到广场」切档保留选择器内部状态。
class PlazaDraftPickerController extends ChangeNotifier {
  PlazaDraftPickerController({
    String? initialDraftId,
  }) : selectedDraftId = initialDraftId;

  String? selectedDraftId;
  String? pendingDraftName;
  String searchQuery = '';
  bool creatingDraft = false;
  final TextEditingController searchController = TextEditingController();
  final TextEditingController newDraftController = TextEditingController();
  String? createError;

  bool get hasSelection =>
      selectedDraftId != null ||
      (pendingDraftName != null && pendingDraftName!.trim().isNotEmpty);

  PlazaDraftChoice? buildChoice() {
    if (pendingDraftName != null &&
        selectedDraftId == _kPendingDraftKey) {
      final name = pendingDraftName!.trim();
      if (name.isEmpty) return null;
      return PlazaDraftChoice(newTitle: name);
    }
    if (selectedDraftId != null && selectedDraftId != _kPendingDraftKey) {
      return PlazaDraftChoice(localId: selectedDraftId);
    }
    return null;
  }

  void toggleDraft(String key) {
    selectedDraftId = selectedDraftId == key ? null : key;
    notifyListeners();
  }

  void setSearchQuery(String query) {
    searchQuery = query;
    notifyListeners();
  }

  void setCreating(bool open) {
    creatingDraft = open;
    createError = null;
    if (!open) newDraftController.clear();
    notifyListeners();
  }

  void selectExistingAndClearSearch(String localId) {
    selectedDraftId = localId;
    searchQuery = '';
    searchController.clear();
    creatingDraft = false;
    createError = null;
    newDraftController.clear();
    notifyListeners();
  }

  void stagePendingDraft(String name) {
    pendingDraftName = name;
    selectedDraftId = _kPendingDraftKey;
    creatingDraft = false;
    createError = null;
    newDraftController.clear();
    notifyListeners();
  }

  void setCreateError(String? error) {
    createError = error;
    notifyListeners();
  }

  @override
  void dispose() {
    searchController.dispose();
    newDraftController.dispose();
    super.dispose();
  }
}

const String _kPendingDraftKey = '__pending_new_draft__';

/// 独立入口（无本地收藏夹切档需求时）直接打开草稿选择器。
Future<void> showPlazaDraftPicker(
  BuildContext context,
  PlazaDestination destination,
) async {
  final picker = PlazaDraftPickerController();
  try {
    final choice = await showModalBottomSheet<PlazaDraftChoice>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: DraggableScrollableSheet(
          initialChildSize: .68,
          minChildSize: .45,
          maxChildSize: .92,
          expand: false,
          builder: (context, controller) => Column(
            children: [
              Text('分享到广场', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 4),
              Expanded(
                child: PlazaDraftPicker(
                  destination: destination,
                  controller: controller,
                  pickerController: picker,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (context.mounted && choice != null) {
      await destination.edit(context, choice);
    }
  } finally {
    picker.dispose();
  }
}

String _formatRelativeSavedTime(Object? rawUpdatedAt) {
  if (rawUpdatedAt is! num || rawUpdatedAt <= 0) return '尚未保存';
  final savedAt = DateTime.fromMillisecondsSinceEpoch(rawUpdatedAt.toInt());
  final now = DateTime.now();
  final diff = now.difference(savedAt);
  if (diff.inSeconds < 60) return '刚刚 保存';
  if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前 保存';
  if (savedAt.year == now.year &&
      savedAt.month == now.month &&
      savedAt.day == now.day) {
    final hh = savedAt.hour.toString().padLeft(2, '0');
    final mm = savedAt.minute.toString().padLeft(2, '0');
    return '今天 $hh:$mm 保存';
  }
  final days = diff.inDays <= 0 ? 1 : diff.inDays;
  return '$days 天前 保存';
}

class PlazaDraftPicker extends StatefulWidget {
  const PlazaDraftPicker({
    super.key,
    required this.destination,
    required this.controller,
    this.pickerController,
    this.selectedId,
    this.onSelected,
  });

  final PlazaDestination destination;
  final ScrollController controller;
  final PlazaDraftPickerController? pickerController;
  final String? selectedId;
  final ValueChanged<String?>? onSelected;

  @override
  State<PlazaDraftPicker> createState() => _PlazaDraftPickerState();
}

class _PlazaDraftPickerState extends State<PlazaDraftPicker> {
  PlazaDraftPickerController? _ownedController;
  final _creatorKey = GlobalKey();
  final _creatorFocus = FocusNode();

  PlazaDraftPickerController get _picker =>
      widget.pickerController ??
      (_ownedController ??=
          PlazaDraftPickerController(initialDraftId: widget.selectedId));

  @override
  void initState() {
    super.initState();
    _picker.addListener(_onPickerChanged);
  }

  @override
  void didUpdateWidget(covariant PlazaDraftPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pickerController != widget.pickerController) {
      (oldWidget.pickerController ?? _ownedController)
          ?.removeListener(_onPickerChanged);
      _picker.addListener(_onPickerChanged);
    }
  }

  @override
  void dispose() {
    _picker.removeListener(_onPickerChanged);
    _ownedController?.dispose();
    _creatorFocus.dispose();
    super.dispose();
  }

  void _onPickerChanged() {
    if (mounted) setState(() {});
  }

  void _openCreator() {
    _picker.setCreating(true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _creatorKey.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          alignment: 0.9,
        );
      }
      _creatorFocus.requestFocus();
    });
  }

  void _submitNewDraft(List<PlazaJson> drafts) {
    final name = _picker.newDraftController.text.trim();
    if (name.isEmpty) {
      _picker.setCreateError('请输入清单名称');
      return;
    }
    if (name.contains('"')) {
      _picker.setCreateError('清单名称不能包含英文双引号');
      return;
    }
    if (name.runes.length > 40) {
      _picker.setCreateError('清单名称最多 40 个字');
      return;
    }
    final existing = drafts.where((d) {
      final title = (d['title'] as String? ?? '').trim();
      return title == name;
    }).firstOrNull;
    FocusScope.of(context).unfocus();
    if (existing != null) {
      final id = existing['localId']?.toString();
      if (id != null) {
        _picker.selectExistingAndClearSearch(id);
        widget.onSelected?.call(id);
        return;
      }
    }
    _picker.stagePendingDraft(name);
    widget.onSelected?.call(null);
  }

  String? _capacityError(List<PlazaJson> drafts) {
    if (!_picker.hasSelection) return null;
    final entries = widget.destination.entries;
    final selectedExisting = _picker.selectedDraftId != null &&
            _picker.selectedDraftId != _kPendingDraftKey
        ? drafts
            .where((d) => d['localId'] == _picker.selectedDraftId)
            .firstOrNull
        : null;
    try {
      final draftCopy = <String, dynamic>{
        'items': [
          for (final item in plazaRows(selectedExisting?['items'])) {...item}
        ]
      };
      addPlazaEntries(draftCopy, entries);
      return null;
    } on FormatException catch (e) {
      return e.message;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final entries = widget.destination.entries;
    final offline = entries.where((item) => !hasOnlineIdentity(item)).length;
    return FutureBuilder<List<PlazaJson>>(
      future: widget.destination._drafts,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return const Center(child: Text('读取本地草稿失败，请关闭后重试'));
        }
        final drafts = snapshot.data;
        if (drafts == null) {
          return const Center(child: CircularProgressIndicator());
        }

        final query = _picker.searchQuery.trim().toLowerCase();
        final filtered = query.isEmpty
            ? drafts
            : drafts.where((d) {
                final title = (d['title'] as String? ?? '未命名清单').toLowerCase();
                return title.contains(query);
              }).toList();
        final pendingName = _picker.pendingDraftName?.trim();
        final showPendingRow = pendingName != null &&
            pendingName.isNotEmpty &&
            (query.isEmpty || pendingName.toLowerCase().contains(query));
        final totalCount = drafts.length + (pendingName != null ? 1 : 0);
        final error = _capacityError(drafts);
        final canSave =
            _picker.hasSelection && error == null && entries.isNotEmpty;

        return Column(
          children: [
            Expanded(
              child: ListView(
                controller: widget.controller,
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: cs.secondaryContainer,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.check_circle_outline_rounded,
                              size: 14,
                              color: cs.onSecondaryContainer,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '已选 ${entries.length} 本',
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
                        child: Text(
                          '选择或新建一份本地草稿 · 仅保存到本地草稿清单',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: PlazaType.bodySmall(context)
                              .copyWith(fontSize: 11.5),
                        ),
                      ),
                    ],
                  ),
                  if (offline > 0) ...[
                    const SizedBox(height: 8),
                    Text(
                      '其中 $offline 部缺少在线来源，只能留在本地草稿，发布前需移除。',
                      style: theme.textTheme.bodySmall?.copyWith(color: cs.error),
                    ),
                  ],
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '本地分享清单草稿',
                          style: PlazaType.bodySmall(context).copyWith(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                      Text(
                        '共 $totalCount 份 · 单选',
                        style: PlazaType.bodySmall(context).copyWith(
                          fontSize: 11.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    key: const ValueKey('plaza-draft-search'),
                    controller: _picker.searchController,
                    onChanged: _picker.setSearchQuery,
                    textInputAction: TextInputAction.search,
                    decoration: InputDecoration(
                      hintText: '搜索草稿名称',
                      isDense: true,
                      prefixIcon: const Icon(Icons.search_rounded, size: 20),
                      suffixIcon: _picker.searchQuery.isEmpty
                          ? null
                          : IconButton(
                              tooltip: '清空搜索',
                              icon: const Icon(Icons.close_rounded, size: 18),
                              onPressed: () {
                                _picker.searchController.clear();
                                _picker.setSearchQuery('');
                              },
                            ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide:
                            BorderSide(color: cs.outlineVariant, width: 0.9),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide:
                            BorderSide(color: cs.outlineVariant, width: 0.9),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (filtered.isEmpty && !showPendingRow)
                    _DraftEmptyState(
                      searching: query.isNotEmpty,
                    )
                  else
                    Material(
                      color: cs.surface,
                      clipBehavior: Clip.antiAlias,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                        side: BorderSide(color: cs.outlineVariant, width: 0.8),
                      ),
                      child: Column(
                        children: [
                          for (var i = 0; i < filtered.length; i++) ...[
                            if (i > 0)
                              Divider(
                                height: 0.7,
                                thickness: 0.7,
                                indent: 60,
                                endIndent: 12,
                                color: cs.outlineVariant.withValues(alpha: 0.7),
                              ),
                            _DraftOptionRow(
                              key: ValueKey(
                                  'plaza-destination-${filtered[i]['localId']}'),
                              icon: Icons.description_outlined,
                              title: ((filtered[i]['title'] as String? ?? '')
                                      .trim()
                                      .isEmpty)
                                  ? '未命名清单'
                                  : (filtered[i]['title'] as String).trim(),
                              subtitle:
                                  '${plazaRows(filtered[i]['items']).length} 条 · ${_formatRelativeSavedTime(filtered[i]['updatedAt'])}',
                              selected: _picker.selectedDraftId ==
                                  filtered[i]['localId'],
                              onTap: () {
                                final id = filtered[i]['localId'] as String;
                                _picker.toggleDraft(id);
                                widget.onSelected?.call(
                                    _picker.selectedDraftId == id ? id : null);
                              },
                            ),
                          ],
                          if (showPendingRow) ...[
                            if (filtered.isNotEmpty)
                              Divider(
                                height: 0.7,
                                thickness: 0.7,
                                indent: 60,
                                endIndent: 12,
                                color: cs.outlineVariant.withValues(alpha: 0.7),
                              ),
                            _DraftOptionRow(
                              key: const ValueKey(
                                  'plaza-destination-pending'),
                              icon: Icons.note_add_outlined,
                              title: pendingName,
                              subtitle: '将新建 · 保存后创建',
                              selected:
                                  _picker.selectedDraftId == _kPendingDraftKey,
                              onTap: () {
                                _picker.toggleDraft(_kPendingDraftKey);
                                widget.onSelected?.call(null);
                              },
                            ),
                          ],
                        ],
                      ),
                    ),
                  if (_picker.creatingDraft) ...[
                    const SizedBox(height: 12),
                    Container(
                      key: _creatorKey,
                      padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
                      decoration: BoxDecoration(
                        color: cs.surface,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: cs.primary.withValues(alpha: 0.45),
                          width: 1.2,
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '新建清单',
                                      style: PlazaType.itemTitle(context)
                                          .copyWith(fontSize: 14),
                                    ),
                                    Text(
                                      '将保存到「我的清单 · 草稿」',
                                      style: PlazaType.bodySmall(context)
                                          .copyWith(fontSize: 11.5),
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(
                                tooltip: '收起新建',
                                icon: const Icon(Icons.close_rounded, size: 18),
                                onPressed: () => _picker.setCreating(false),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Expanded(
                                child: TextField(
                                  key: const ValueKey('plaza-new-draft-input'),
                                  controller: _picker.newDraftController,
                                  focusNode: _creatorFocus,
                                  maxLength: 40,
                                  textInputAction: TextInputAction.done,
                                  onSubmitted: (_) => _submitNewDraft(drafts),
                                  onChanged: (_) {
                                    if (_picker.createError != null) {
                                      _picker.setCreateError(null);
                                    }
                                  },
                                  decoration: InputDecoration(
                                    hintText: '例如：周末书单',
                                    counterText: '',
                                    isDense: true,
                                    errorText: _picker.createError,
                                    border: OutlineInputBorder(
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              TextButton(
                                key: const ValueKey('plaza-new-draft-confirm'),
                                onPressed: () => _submitNewDraft(drafts),
                                child: const Text(
                                  '新建\n并选中',
                                  textAlign: TextAlign.center,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    error,
                    style: theme.textTheme.bodySmall?.copyWith(color: cs.error),
                  ),
                ),
              ),
            Divider(height: 1, thickness: 0.7, color: cs.outlineVariant),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                child: Row(
                  children: [
                    Expanded(
                      flex: 1,
                      child: SizedBox(
                        height: 54,
                        child: FilledButton.tonalIcon(
                          key: const ValueKey('plaza-new-draft-button'),
                          onPressed: _openCreator,
                          icon: const Icon(Icons.add_rounded, size: 16),
                          label: const Text(
                            '新建清单',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            textStyle: theme.textTheme.labelLarge?.copyWith(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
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
                          key: const ValueKey('plaza-draft-save-button'),
                          onPressed: canSave
                              ? () {
                                  if (ModalRoute.of(context)?.isCurrent !=
                                      true) {
                                    return;
                                  }
                                  final choice = _picker.buildChoice();
                                  if (choice != null) {
                                    Navigator.pop(context, choice);
                                  }
                                }
                              : null,
                          icon: const Icon(Icons.save_outlined, size: 18),
                          label: const Text('保存'),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _DraftOptionRow extends StatelessWidget {
  const _DraftOptionRow({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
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
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: PlazaType.body(context).copyWith(
                        fontSize: 14,
                        fontWeight:
                            selected ? FontWeight.w700 : FontWeight.w600,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                          PlazaType.bodySmall(context).copyWith(fontSize: 11.5),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: selected ? cs.primary : cs.surface,
                  border: Border.all(
                    color: selected ? cs.primary : cs.outline,
                    width: 1.5,
                  ),
                ),
                child: selected
                    ? Icon(Icons.check_rounded, size: 15, color: cs.onPrimary)
                    : null,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DraftEmptyState extends StatelessWidget {
  const _DraftEmptyState({required this.searching});
  final bool searching;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.outlineVariant, width: 0.8),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            searching ? Icons.search_off_rounded : Icons.folder_off_outlined,
            size: 32,
            color: cs.onSurfaceVariant,
          ),
          const SizedBox(height: 8),
          Text(
            searching ? '没有找到匹配的草稿' : '还没有本地清单草稿',
            style: PlazaType.itemTitle(context).copyWith(fontSize: 14),
          ),
          const SizedBox(height: 4),
          Text(
            searching
                ? '换个关键词，或点下方「新建清单」起一份。'
                : '点下方「新建清单」起一份。',
            style: PlazaType.bodySmall(context).copyWith(fontSize: 12),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }
}
