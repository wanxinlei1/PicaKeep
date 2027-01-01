/// 分享清单 · 「选择作品」多选页。
///
/// 从「我的清单」的「新建清单」进入：3 列（360 及以上）/ 2 列（320 等窄屏）
/// 的藏书票式多选网格，全部样目取自 mock 的全年龄条目（去重、不读真实收藏、
/// 不出现任何真实封面图或成人内容）。
///
/// 交互：
/// * 点封面卡片切换选中；顶部「清空」在有选择时可用；
/// * 底部固定栏显示「已选 N 项」与主按钮「收藏+」，未选任何作品时按钮禁用；
/// * 按「收藏+」打开 [showShareDestinationSheet]（两档去向选择器）：
///   - 左档「收藏到本地」确认 → 清空已选（退出多选）、提示
///     「已添加 N 本到 M 个收藏夹」（预览不写真实数据）；
///   - 右档「分享到广场」确认（保存）→ 把选中的作品并入所选本地草稿，或按
///     输入的名字新建清单草稿；保存后直接回到「我的清单」的草稿栏（不再
///     直接进编辑器；需要继续整理时从草稿卡进入）；
/// * 取消 / 返回 / 下滑关闭浮层：什么都不写，选择保持原样。
library;

import 'package:flutter/material.dart';

import '../mock_data.dart';
import '../models.dart';
import '../tokens.dart';
import '../widgets/cover_art.dart';
import '../widgets/plaza_feedback.dart';
import '../widgets/share_destination_sheet.dart';

/// 选择页的本地样目主人（与「我的清单」里的本地草稿同一个虚构身份）。
const ShareAuthor _localOwner = ShareAuthor(
  nickname: '纸灯',
  tint: AuthorTint.plum,
  signature: '在旧书摊前走不动路。',
);

/// 从 mock 的全年龄条目里按固定顺序去重，得到可选样目（13 本）。
List<ShareItem> _buildSampleItems() {
  final Set<String> seen = <String>{};
  final List<ShareItem> items = <ShareItem>[];
  for (final ShareList list in SharePlazaMock.lists) {
    for (final ShareItem item in list.items) {
      if (!item.safe) continue; // 只展示全年龄样目，不出现任何成人内容。
      if (seen.add(item.title)) items.add(item);
    }
  }
  return List<ShareItem>.unmodifiable(items);
}

class PickItemsPage extends StatefulWidget {
  const PickItemsPage({super.key, this.drafts = const <ShareList>[]});

  /// 「我的清单」里现有的本地草稿：右档可把它们作为去向；确认后把选中的
  /// 作品并入所选草稿再进编辑器。
  final List<ShareList> drafts;

  @override
  State<PickItemsPage> createState() => _PickItemsPageState();
}

class _PickItemsPageState extends State<PickItemsPage> {
  late final List<ShareItem> _catalog;

  /// 以作品名为稳定身份（mock 样目里标题唯一）。
  final Set<String> _selected = <String>{};

  /// 防止浮层 / 编辑器尚未关闭时重复触发。
  bool _sheetOpen = false;

  @override
  void initState() {
    super.initState();
    _catalog = _buildSampleItems();
  }

  int get _selectedCount => _selected.length;

  List<ShareItem> _selectedItems() => <ShareItem>[
        for (final ShareItem item in _catalog)
          if (_selected.contains(item.title)) item,
      ];

  void _toggle(ShareItem item) {
    setState(() {
      if (!_selected.remove(item.title)) _selected.add(item.title);
    });
  }

  void _clearSelection() {
    if (_selected.isEmpty) return;
    setState(_selected.clear);
  }

  /// 按「收藏+」：打开两档去向选择器，带上已选数与确认回调。
  Future<void> _openDestination() async {
    if (_selected.isEmpty || _sheetOpen) return;
    _sheetOpen = true;
    try {
      await showShareDestinationSheet(
        context,
        selectedCount: _selectedCount,
        draftLists: widget.drafts,
        onConfirmed: _handleDestinationConfirmed,
      );
    } finally {
      _sheetOpen = false;
    }
  }

  /// 只有用户按下浮层底部的确认按钮、浮层关闭后才会走到这里。
  void _handleDestinationConfirmed(ShareDestinationResult result) {
    if (!mounted) return;
    switch (result.destination) {
      case ShareDestination.localFavorites:
        // 预览不写真实数据：清空已选（退出多选），并用一条轻提示反馈结果。
        setState(_selected.clear);
        showPlazaMessage(
          context,
          '已添加 ${result.itemCount} 本到 ${result.folderNames.length} 个收藏夹',
        );
      case ShareDestination.plazaDraft:
        _saveDraft(result);
    }
  }

  /// 右档确认（保存）：并入草稿或新建草稿，保存后回到「我的清单」草稿栏。
  /// 不直接进入编辑器；需要继续整理时从草稿卡进编辑器。
  void _saveDraft(ShareDestinationResult result) {
    final List<ShareItem> picked = _selectedItems();
    if (picked.isEmpty) return;
    final ShareList draft = _composeDraft(result, picked);
    showPlazaMessage(
      context,
      result.isNewDraft
          ? '已保存到新清单「${draft.title}」'
          : '已保存到本地草稿「${draft.title}」',
    );
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop<ShareList>(draft);
    }
  }

  /// 右档选中的草稿 → 保存后的 [ShareList]。
  ///
  /// * 选已有草稿：保留标题 / 简介 / 标签 / 类型，把选中的作品去重后追加；
  /// * 选待新建清单：用输入的名字 + 选中作品组一份全年龄清单。
  ShareList _composeDraft(
      ShareDestinationResult result, List<ShareItem> picked) {
    final String stamp = _todayTimeLabel();
    final String? chosenId = result.draftId;
    if (chosenId != null) {
      for (final ShareList draft in widget.drafts) {
        if (draft.id != chosenId) continue;
        return ShareList(
          id: draft.id,
          title: draft.title,
          description: draft.description,
          author: draft.author,
          updatedLabel: stamp,
          tags: draft.tags,
          items: _mergeItems(draft.items, picked),
          type: draft.type,
        );
      }
    }
    final String newTitle = result.draftTitle?.trim() ?? '';
    return ShareList(
      id: 'local-draft-${DateTime.now().microsecondsSinceEpoch}',
      title: newTitle.isEmpty ? '未命名清单' : newTitle,
      description: '',
      author: _localOwner,
      updatedLabel: stamp,
      tags: const <String>[],
      items: picked,
      type: ShareListType.allAges,
    );
  }

  List<ShareItem> _mergeItems(List<ShareItem> base, List<ShareItem> picked) {
    final Set<String> titles = <String>{
      for (final ShareItem item in base) item.title,
    };
    return <ShareItem>[
      ...base,
      for (final ShareItem item in picked)
        if (titles.add(item.title)) item,
    ];
  }

  String _todayTimeLabel() {
    final DateTime now = DateTime.now();
    final String hh = now.hour.toString().padLeft(2, '0');
    final String mm = now.minute.toString().padLeft(2, '0');
    return '今天 $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool hasSelection = _selected.isNotEmpty;

    return Scaffold(
      backgroundColor: cs.surface,
      body: SafeArea(
        bottom: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
            child: Column(
              children: <Widget>[
                _PickTopBar(
                  hasSelection: hasSelection,
                  onBack: () => Navigator.of(context).maybePop(),
                  onClear: _clearSelection,
                ),
                const _PickIntro(),
                Expanded(
                  child: LayoutBuilder(
                    builder: (
                      BuildContext context,
                      BoxConstraints constraints,
                    ) {
                      // 宽一点排 3 列看到更多；320/360 排 2 列保证封面与标题可读。
                      final bool narrow = constraints.maxWidth < 340;
                      final int columns = narrow ? 2 : 3;
                      const double hPadding = 16;
                      const double gap = 12;
                      final double gridWidth =
                          constraints.maxWidth - hPadding * 2;
                      final double cardWidth =
                          (gridWidth - gap * (columns - 1)) / columns;
                      // 卡片里封面宽 = 卡宽 - 左右内边距 12，比例 3:4。
                      final double coverHeight = (cardWidth - 12) * 4 / 3;
                      final TextScaler scaler =
                          MediaQuery.textScalerOf(context);
                      final double textHeight = scaler.scale(13.5) * 1.3 * 2 +
                          scaler.scale(11.5) * 1.35;
                      // 封面 + 标题/作者两行 + 间距与内边距，留 4 的余量。
                      final double mainAxisExtent =
                          coverHeight + textHeight + 26;

                      return GridView.builder(
                        key: const ValueKey<String>('pick-items-grid'),
                        padding: const EdgeInsets.fromLTRB(
                          hPadding,
                          8,
                          hPadding,
                          24,
                        ),
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: columns,
                          crossAxisSpacing: gap,
                          mainAxisSpacing: 14,
                          mainAxisExtent: mainAxisExtent,
                        ),
                        itemCount: _catalog.length,
                        itemBuilder: (BuildContext context, int index) {
                          final ShareItem item = _catalog[index];
                          return _PickItemCard(
                            item: item,
                            selected: _selected.contains(item.title),
                            onTap: () => _toggle(item),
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
      ),
      bottomNavigationBar: _PickBottomBar(
        selectedCount: _selectedCount,
        onAdd: _openDestination,
      ),
    );
  }
}

// ───────────────────────────── 顶栏 / 导读 ─────────────────────────────

class _PickTopBar extends StatelessWidget {
  const _PickTopBar({
    required this.hasSelection,
    required this.onBack,
    required this.onClear,
  });

  final bool hasSelection;
  final VoidCallback onBack;
  final VoidCallback onClear;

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
              tooltip: '返回我的清单',
              icon: Icon(Icons.arrow_back_rounded, color: cs.onSurface),
            ),
            const SizedBox(width: 2),
            Expanded(
              child: Text(
                '选择作品',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PlazaType.pageTitle(context),
              ),
            ),
            TextButton.icon(
              key: const ValueKey<String>('pick-clear-button'),
              onPressed: hasSelection ? onClear : null,
              icon: const Icon(Icons.clear_all_rounded, size: 18),
              label: const Text('清空'),
              style: TextButton.styleFrom(
                foregroundColor: cs.primary,
                minimumSize: const Size(48, 48),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                textStyle: PlazaType.action(context, color: cs.primary),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 卷首：一句「从收藏里挑」的栏目按语 + 样目说明。
class _PickIntro extends StatelessWidget {
  const _PickIntro();

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                width: 3,
                height: 12,
                decoration: BoxDecoration(
                  color: cs.primary,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 6),
              Text('从收藏里挑', style: PlazaType.eyebrow(context)),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '想放进这份清单的作品',
            style: PlazaType.pageTitle(context).copyWith(fontSize: 18),
          ),
          const SizedBox(height: 4),
          Text(
            '可多选；点封面选中，再点一次取消。以下为全年龄预览样目。',
            style: PlazaType.bodySmall(context).copyWith(
              fontSize: 12.5,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }
}

// ───────────────────────────── 作品卡片 ─────────────────────────────

class _PickItemCard extends StatelessWidget {
  const _PickItemCard({
    required this.item,
    required this.selected,
    required this.onTap,
  });

  final ShareItem item;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Semantics(
      key: ValueKey<String>('pick-item-${item.title}'),
      button: true,
      selected: selected,
      label: '《${item.title}》，${item.author}，${item.tag}',
      hint: selected ? '已选择，点按取消' : '点按选择',
      onTap: onTap,
      excludeSemantics: true,
      child: Material(
        color: selected ? cs.secondaryContainer : cs.surfaceContainer,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(
            color: selected ? cs.primary : cs.outlineVariant,
            width: selected ? 1.4 : 1,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                LayoutBuilder(
                  builder: (
                    BuildContext context,
                    BoxConstraints constraints,
                  ) {
                    final double width = constraints.maxWidth;
                    final double height = width * 4 / 3;
                    return Stack(
                      children: <Widget>[
                        CoverArt(
                          motif: item.motif,
                          glyph: coverGlyphFor(item.title),
                          width: width,
                          height: height,
                          borderRadius: 10,
                        ),
                        Positioned(
                          top: 5,
                          right: 5,
                          child: _PickBadge(selected: selected),
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 7),
                Text(
                  item.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.itemTitle(context).copyWith(
                    fontSize: 13.5,
                    height: 1.3,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                    color: selected ? cs.onSecondaryContainer : cs.onSurface,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  item.author,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.meta(
                    context,
                    color: selected
                        ? cs.onSecondaryContainer
                        : cs.onSurfaceVariant,
                  ).copyWith(fontSize: 11.5),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 封面右上角的选择徽标：未选 = 纸面 + 加号；选中 = primary 实心 + 对勾。
class _PickBadge extends StatelessWidget {
  const _PickBadge({required this.selected});

  final bool selected;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
      width: 26,
      height: 26,
      decoration: BoxDecoration(
        color: selected ? cs.primary : cs.surface.withValues(alpha: 0.94),
        shape: BoxShape.circle,
        border: Border.all(
          color: selected ? cs.primary : cs.outlineVariant,
          width: 1,
        ),
      ),
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 120),
        child: selected
            ? Icon(
                Icons.check_rounded,
                key: const ValueKey<String>('on'),
                size: 17,
                color: cs.onPrimary,
              )
            : Icon(
                Icons.add_rounded,
                key: const ValueKey<String>('off'),
                size: 16,
                color: cs.onSurfaceVariant,
              ),
      ),
    );
  }
}

// ───────────────────────────── 底部操作栏 ─────────────────────────────

class _PickBottomBar extends StatelessWidget {
  const _PickBottomBar({
    required this.selectedCount,
    required this.onAdd,
  });

  final int selectedCount;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool enabled = selectedCount > 0;
    return Material(
      color: cs.surface,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: cs.outlineVariant, width: 0.6),
          ),
        ),
        child: SafeArea(
          top: false,
          // 同 PlazaBottomBar：只包住底栏自身高度，避免在松约束里撑满整屏。
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            '已选 $selectedCount 项',
                            key: const ValueKey<String>('pick-selected-count'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: PlazaType.sectionTitle(context)
                                .copyWith(fontSize: 15),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            enabled ? '点「收藏+」选择去向' : '先挑几本喜欢的作品',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style:
                                PlazaType.meta(context).copyWith(fontSize: 11),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    SizedBox(
                      height: 50,
                      child: FilledButton.icon(
                        key: const ValueKey<String>('pick-add-button'),
                        onPressed: enabled ? onAdd : null,
                        icon: const Icon(
                          Icons.bookmark_add_outlined,
                          size: 19,
                        ),
                        label: const Text('收藏+'),
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(112, 50),
                          padding: const EdgeInsets.symmetric(horizontal: 18),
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
    );
  }
}
