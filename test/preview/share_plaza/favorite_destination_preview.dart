// PicaKeep「收藏去向 · 两档选择器」四入口可交互设计预览。
//
// dart_live：
//   projectDir = D:\Flutter_Projucts\PicaComic\PicaKeep
//   target     = test/preview/share_plaza/favorite_destination_preview.dart
//   kind/size  = app / 390x844；mode = interactive
//
// 这里展示的是「本地收藏 / 在线收藏 / 网络搜索结果 / 已下载」四处多选后的
// 「收藏+」：点击后弹同一个两档去向面板（复用广场已有的 ShareDestinationSheet）：
//   * 收藏到本地：分组筛收藏夹 + 多选 + 新建收藏夹，确认提示「已添加 N 本到 M 个收藏夹」；
//   * 分享到广场：选择已有清单草稿，或在列表底部新建一份；点「保存」后
//     存入本地草稿（不再直接进编辑器）。
//
// 自包含：独立 MaterialApp + 当前暖紫 tokens；不写真实收藏库 / 草稿 / 发布数据。
library;

import 'package:flutter/material.dart';

import 'mock_data.dart';
import 'models.dart';
import 'pages/my_lists_page.dart';
import 'tokens.dart';
import 'widgets/cover_art.dart';
import 'widgets/plaza_feedback.dart';
import 'widgets/share_destination_sheet.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const FavoriteDestinationPreviewApp());
}

/// 四处收藏入口。
enum FavoriteDestinationScene {
  localFavorites,
  onlineFavorites,
  networkSearch,
  downloaded,
}

extension FavoriteDestinationSceneX on FavoriteDestinationScene {
  String get label => switch (this) {
        FavoriteDestinationScene.localFavorites => '本地收藏',
        FavoriteDestinationScene.onlineFavorites => '在线收藏',
        FavoriteDestinationScene.networkSearch => '网络搜索',
        FavoriteDestinationScene.downloaded => '已下载',
      };

  int get selectedCount => switch (this) {
        FavoriteDestinationScene.localFavorites => 2,
        FavoriteDestinationScene.onlineFavorites => 3,
        FavoriteDestinationScene.networkSearch => 2,
        FavoriteDestinationScene.downloaded => 4,
      };

  String get entryTitle => switch (this) {
        FavoriteDestinationScene.localFavorites => '雨天书单',
        FavoriteDestinationScene.onlineFavorites => '在线收藏 · Pixiv',
        FavoriteDestinationScene.networkSearch => '网络搜索结果',
        FavoriteDestinationScene.downloaded => '已下载',
      };

  String get entrySubtitle => switch (this) {
        FavoriteDestinationScene.localFavorites => '本地收藏 · 已选 2 本',
        FavoriteDestinationScene.onlineFavorites => '在线收藏 · 已选 3 本',
        FavoriteDestinationScene.networkSearch => '搜索「雨夜」· 已选 2 本',
        FavoriteDestinationScene.downloaded => '已下载 · 已选 4 本',
      };

  /// 当前入口里亮着的条目（从 mock 取真实 ShareItem 用于草稿 / 背景列表）。
  List<String> get selectedTitles => switch (this) {
        FavoriteDestinationScene.localFavorites => const <String>[
            '猫与旧书店',
            '雨夜慢车',
          ],
        FavoriteDestinationScene.onlineFavorites => const <String>[
            '雨夜慢车',
            '纸上花园',
            '云上邮差',
          ],
        FavoriteDestinationScene.networkSearch => const <String>[
            '雨夜慢车',
            '巷口的白猫',
          ],
        FavoriteDestinationScene.downloaded => const <String>[
            '猫与旧书店',
            '雨夜慢车',
            '纸上花园',
            '云上邮差',
          ],
      };
}

class FavoriteDestinationPreviewApp extends StatelessWidget {
  const FavoriteDestinationPreviewApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '收藏去向 · 两档选择器',
      debugShowCheckedModeBanner: false,
      theme: buildSharePlazaTheme(Brightness.light),
      home: const FavoriteDestinationPreviewPage(),
    );
  }
}

class FavoriteDestinationPreviewPage extends StatefulWidget {
  const FavoriteDestinationPreviewPage({super.key});

  @override
  State<FavoriteDestinationPreviewPage> createState() =>
      _FavoriteDestinationPreviewPageState();
}

class _FavoriteDestinationPreviewPageState
    extends State<FavoriteDestinationPreviewPage> {
  FavoriteDestinationScene _scene = FavoriteDestinationScene.onlineFavorites;
  bool _sheetOpen = false;
  ShareDestinationResult? _lastResult;
  String? _lastDraftTitle;

  final List<ShareList> _draftLists = <ShareList>[
    for (final MyListEntry entry in MyListsSampleData.drafts) entry.list,
    ..._extraDraftSamples(),
  ];

  /// 示意页额外注入 9 份草稿（总共 12 份），用来预览多草稿时的搜索与
  /// 限高滚动；真实数据不写库。
  static List<ShareList> _extraDraftSamples() {
    final ShareList base = MyListsSampleData.drafts.first.list;
    const List<String> titles = <String>[
      '梅雨季的手账',
      '慢读三十分钟',
      '通勤短篇集',
      '夏夜故事集',
      '旧书店寻宝',
      '城市漫游手册',
      '睡前小故事',
      '雨天与猫',
      '旅行手记',
    ];
    return <ShareList>[
      for (int i = 0; i < titles.length; i++)
        ShareList(
          id: 'local-draft-extra-${i + 1}',
          title: titles[i],
          description: '多草稿预览样本',
          author: MyListsSampleData.owner,
          updatedLabel: '${i + 2} 天前',
          tags: const <String>[],
          items: base.items,
          type: ShareListType.allAges,
        ),
    ];
  }

  @override
  void initState() {
    super.initState();
    // 进入预览即弹出两档去向面板；关闭后可切换入口 / 再点底栏「收藏+」重开。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _openDestination();
    });
  }

  Future<void> _openDestination() async {
    if (_sheetOpen) return;
    _sheetOpen = true;
    try {
      await showShareDestinationSheet(
        context,
        selectedCount: _scene.selectedCount,
        draftLists: _draftLists,
        onConfirmed: _handleConfirmed,
      );
    } finally {
      _sheetOpen = false;
    }
  }

  Future<void> _selectScene(FavoriteDestinationScene scene) async {
    if (_sheetOpen) return;
    setState(() {
      _scene = scene;
      _lastResult = null;
      _lastDraftTitle = null;
    });
    await _openDestination();
  }

  void _handleConfirmed(ShareDestinationResult result) {
    if (!mounted) return;
    setState(() => _lastResult = result);
    switch (result.destination) {
      case ShareDestination.localFavorites:
        showPlazaMessage(
          context,
          '已添加 ${result.itemCount} 本到 ${result.folderNames.length} 个收藏夹',
        );
      case ShareDestination.plazaDraft:
        final List<ShareItem> picked = _selectedItems();
        if (picked.isEmpty) return;
        final ShareList draft = _composeDraft(result, picked);
        setState(() {
          _lastDraftTitle = draft.title;
          final int index = _draftLists.indexWhere(
            (ShareList item) => item.id == draft.id,
          );
          if (index >= 0) {
            _draftLists[index] = draft;
          } else {
            _draftLists.insert(0, draft);
          }
        });
        showPlazaMessage(
          context,
          result.isNewDraft
              ? '已保存到新清单「${draft.title}」'
              : '已保存到本地草稿「${draft.title}」',
        );
    }
  }

  ShareItem? _findItem(String title) {
    for (final ShareList list in SharePlazaMock.lists) {
      for (final ShareItem item in list.items) {
        if (item.title == title) return item;
      }
    }
    return null;
  }

  List<ShareItem> _selectedItems() {
    final List<ShareItem> picked = <ShareItem>[];
    for (final String title in _scene.selectedTitles) {
      final ShareItem? item = _findItem(title);
      if (item != null) picked.add(item);
    }
    return picked;
  }

  /// 右档确认（保存）：选已有草稿 → 并入选中条目；待新建 → 用输入名称组一份清单。
  ShareList _composeDraft(
    ShareDestinationResult result,
    List<ShareItem> picked,
  ) {
    final String stamp = _todayTimeLabel();
    final String? chosenId = result.draftId;
    if (chosenId != null) {
      for (final ShareList draft in _draftLists) {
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
      author: MyListsSampleData.owner,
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
    final List<ShareItem> selected = _selectedItems();
    return Scaffold(
      key: const ValueKey<String>('favorite-destination-page'),
      backgroundColor: cs.surface,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
            child: Column(
              children: <Widget>[
                _buildTopBar(cs),
                Expanded(
                  child: ListView(
                    key: const ValueKey<String>(
                      'favorite-destination-page-scroll',
                    ),
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                    children: <Widget>[
                      Text(
                        '四处入口，共用一个两档去向',
                        style: PlazaType.sectionTitle(context).copyWith(
                          fontSize: 17,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '本地收藏、在线收藏、网络搜索结果页与已下载，多选后的「收藏+」都打开同一个两档选择器：'
                        '一档「收藏到本地」，一档「分享到广场」——也就是保存到本地清单草稿'
                        '（选已有草稿，或在列表底部新建一份）；点「保存」即存入草稿，不再直接进编辑器。',
                        style: PlazaType.bodySmall(context).copyWith(
                          fontSize: 12.5,
                          height: 1.55,
                        ),
                      ),
                      const SizedBox(height: 14),
                      _sectionLabel('预览入口', '点按切换并打开两档选择器'),
                      Wrap(
                        spacing: 6,
                        runSpacing: 0,
                        children: <Widget>[
                          for (final FavoriteDestinationScene scene
                              in FavoriteDestinationScene.values)
                            _SceneChip(
                              key: ValueKey<String>(
                                'favorite-destination-scene-${scene.name}',
                              ),
                              label: scene.label,
                              selected: _scene == scene,
                              onTap: () => _selectScene(scene),
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      _buildContextCard(cs),
                      const SizedBox(height: 12),
                      _sectionLabel('当前已选', '${_scene.selectedCount} 本'),
                      const SizedBox(height: 6),
                      _buildSelectedCard(cs, selected),
                      if (_lastResult != null) ...<Widget>[
                        const SizedBox(height: 12),
                        _buildLastResult(cs, _lastResult!),
                      ],
                    ],
                  ),
                ),
                _buildBottomBar(cs),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopBar(ColorScheme cs) {
    final bool canPop = Navigator.of(context).canPop();
    return Padding(
      padding: EdgeInsets.fromLTRB(canPop ? 4 : 16, 0, 16, 0),
      child: SizedBox(
        height: 48,
        child: Row(
          children: <Widget>[
            if (canPop) ...<Widget>[
              IconButton(
                key: const ValueKey<String>('favorite-destination-back'),
                tooltip: '返回广场',
                onPressed: () => Navigator.of(context).maybePop(),
                icon: Icon(
                  Icons.arrow_back_rounded,
                  color: cs.onSurface,
                ),
              ),
              const SizedBox(width: 2),
            ],
            Icon(
              Icons.bookmarks_outlined,
              size: 21,
              color: cs.primary,
            ),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                '收藏去向 · 两档选择器',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PlazaType.pageTitle(context),
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: cs.secondaryContainer,
                borderRadius: BorderRadius.circular(PlazaRadius.pill),
              ),
              child: Text(
                '设计稿',
                style: PlazaType.meta(
                  context,
                  color: cs.onSecondaryContainer,
                  fontWeight: FontWeight.w600,
                ).copyWith(fontSize: 10.5),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionLabel(String title, String trailing) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: <Widget>[
          Text(
            title,
            style: PlazaType.eyebrow(
              context,
              color: cs.onSurfaceVariant,
            ),
          ),
          const Spacer(),
          Text(
            trailing,
            maxLines: 1,
            style: PlazaType.meta(context).copyWith(fontSize: 10.5),
          ),
        ],
      ),
    );
  }

  Widget _buildContextCard(ColorScheme cs) {
    return Container(
      key: const ValueKey<String>('favorite-destination-context'),
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.9)),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: cs.primaryContainer,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              Icons.bookmark_add_outlined,
              size: 20,
              color: cs.onPrimaryContainer,
            ),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  _scene.entryTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.itemTitle(context).copyWith(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  _scene.entrySubtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.meta(context).copyWith(fontSize: 11.5),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(PlazaRadius.pill),
            ),
            child: Text(
              '${_scene.selectedCount} 本',
              style: PlazaType.meta(
                context,
                fontWeight: FontWeight.w600,
              ).copyWith(fontSize: 11),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSelectedCard(ColorScheme cs, List<ShareItem> selected) {
    return Material(
      key: const ValueKey<String>('favorite-destination-selected-list'),
      color: cs.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: cs.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: <Widget>[
          for (int i = 0; i < selected.length; i++) ...<Widget>[
            if (i > 0)
              Divider(
                height: 1,
                thickness: 0.7,
                indent: 12,
                endIndent: 12,
                color: cs.outlineVariant.withValues(alpha: 0.7),
              ),
            _SelectedItemRow(item: selected[i]),
          ],
        ],
      ),
    );
  }

  Widget _buildLastResult(
    ColorScheme cs,
    ShareDestinationResult result,
  ) {
    final String text;
    switch (result.destination) {
      case ShareDestination.localFavorites:
        text =
            '本地收藏 · 已添加 ${result.itemCount} 本到 ${result.folderNames.length} 个收藏夹'
            '（${result.folderNames.join('、')}）';
      case ShareDestination.plazaDraft:
        text = '清单草稿 · 已保存到「${_lastDraftTitle ?? '未命名清单'}」';
    }
    return Container(
      key: const ValueKey<String>('favorite-destination-last-result'),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: cs.secondaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 1.5),
            child: Icon(
              Icons.check_circle_outline_rounded,
              size: 16,
              color: cs.onSecondaryContainer,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '上次去向',
                  style: PlazaType.eyebrow(
                    context,
                    color: cs.onSecondaryContainer,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  text,
                  key: const ValueKey<String>(
                    'favorite-destination-last-result-text',
                  ),
                  style: PlazaType.bodySmall(
                    context,
                    color: cs.onSecondaryContainer,
                  ).copyWith(fontSize: 12.5, height: 1.45),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBottomBar(ColorScheme cs) {
    return Container(
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(
          top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.8)),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  '已选 ${_scene.selectedCount} 本',
                  key: const ValueKey<String>('favorite-destination-selected'),
                  style: PlazaType.itemTitle(context).copyWith(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '收藏到本地，或分享到广场草稿',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.meta(context).copyWith(fontSize: 11.5),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          FilledButton.icon(
            key: const ValueKey<String>('favorite-destination-open'),
            onPressed: _openDestination,
            icon: const Icon(Icons.bookmark_add_outlined, size: 18),
            label: const Text('收藏+'),
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 48),
              padding: const EdgeInsets.symmetric(horizontal: 14),
              textStyle: PlazaType.action(context).copyWith(
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 预览入口 chip（场景切换，不属于正式面板）。
class _SceneChip extends StatelessWidget {
  const _SceneChip({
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
      label: '预览入口：$label',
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
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
              decoration: BoxDecoration(
                color: selected ? cs.primaryContainer : cs.surface,
                borderRadius: BorderRadius.circular(PlazaRadius.pill),
                border: Border.all(
                  color: selected
                      ? cs.primary.withValues(alpha: 0.35)
                      : cs.outlineVariant.withValues(alpha: 0.9),
                ),
              ),
              child: Text(
                label,
                maxLines: 1,
                style: PlazaType.tag(
                  context,
                  color: selected ? cs.onPrimaryContainer : cs.onSurfaceVariant,
                ).copyWith(
                  fontSize: 12.5,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SelectedItemRow extends StatelessWidget {
  const _SelectedItemRow({required this.item});

  final ShareItem item;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Semantics(
      label: '${item.title}，作者 ${item.author}，来源 ${item.sourceName}，已选',
      excludeSemantics: true,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 58),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Row(
            children: <Widget>[
              CoverArt(
                motif: item.motif,
                glyph: coverGlyphFor(item.title),
                width: 36,
                height: 44,
                borderRadius: 8,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      item.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: PlazaType.itemTitle(context).copyWith(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${item.author} · ${item.sourceName}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: PlazaType.meta(context).copyWith(fontSize: 11.5),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                Icons.check_circle_rounded,
                size: 22,
                color: cs.primary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
