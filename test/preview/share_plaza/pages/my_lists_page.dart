/// 分享清单 · 「我的清单」页（草稿 / 已发布）。
///
/// 从广场顶栏「我的清单」进入（入口在 `routes.dart` 的
/// `SharePlazaRoutes.openMyLists`）。页面像一册私人书单目录：顶部返回 + 标题 +
/// 一句栏目按语；`草稿 | 已发布` 两档复用 [PlazaSegmentedTabs]；每张清单是一张
/// 「索引卡」——左侧自绘封面叠片，右侧类型小标、标题、条目数 / 全年龄可见数、
/// 上次保存（草稿）或更新时间（已发布）。
///
/// 交互：
/// * 点草稿 / 已发布卡片 → [SharePlazaEditorEntry.editRoute]（档位传全年龄，
///   与卡片上的「全年龄可见」口径一致）；
/// * 底部「新建清单」（空态里也有）→ [PickItemsPage]：选作品 → 收藏+ → 两档
///   去向选择器 → 编辑器；编辑器返回后新草稿 / 合并后的草稿会出现在草稿栏；
/// * 某个 tab 没有内容时显示轻量空态与「新建清单」入口。
///
/// 样例数据全部是本文件内的局部虚构样目（作品条目复用 mock 里的全年龄 /
/// 混合条目，不改 `mock_data.dart`，不读写真实数据）。[drafts] / [published]
/// 可注入，用于空态与测试。
library;

import 'package:flutter/material.dart';

import '../editor_entry.dart';
import '../mock_data.dart';
import '../models.dart';
import '../tokens.dart';
import '../widgets/cover_art.dart';
import '../widgets/plaza_segmented_tabs.dart';
import '../widgets/plaza_state_views.dart';
import 'pick_items_page.dart';

/// 「我的清单」的两个页签。
enum MyListTab {
  drafts('草稿'),
  published('已发布');

  const MyListTab(this.label);

  final String label;
}

/// 「我的清单」里的一项：清单本体 + 卡片上的时间说明。
@immutable
class MyListEntry {
  const MyListEntry({required this.list, required this.savedLabel});

  final ShareList list;

  /// 草稿：如「今天 21:14 保存」；已发布：如「2 天前更新」。
  final String savedLabel;
}

/// 本地样目（全部虚构；作品条目取自 `SharePlazaMock`，不新增 / 不改动 mock）。
abstract final class MyListsSampleData {
  /// 「我」在这份设计稿里的虚构身份（与选作品页新建草稿时一致）。
  static const ShareAuthor owner = ShareAuthor(
    nickname: '纸灯',
    tint: AuthorTint.plum,
    signature: '在旧书摊前走不动路。',
  );

  static ShareItem _item(String title) {
    for (final ShareList list in SharePlazaMock.lists) {
      for (final ShareItem item in list.items) {
        if (item.title == title) return item;
      }
    }
    throw StateError('分享清单样目里没有作品：$title');
  }

  static ShareList _list({
    required String id,
    required String title,
    required String description,
    required List<String> tags,
    required List<String> itemTitles,
    required ShareListType type,
    required String updatedLabel,
  }) =>
      ShareList(
        id: id,
        title: title,
        description: description,
        author: owner,
        updatedLabel: updatedLabel,
        tags: tags,
        items: <ShareItem>[for (final String t in itemTitles) _item(t)],
        type: type,
      );

  /// 草稿样目（3 份）：2 份全年龄 + 1 份混合（全年龄可见 3 条）。
  static final List<MyListEntry> drafts = List<MyListEntry>.unmodifiable(
    <MyListEntry>[
      MyListEntry(
        savedLabel: '今天 21:14 保存',
        list: _list(
          id: 'local-draft-rainy-bookstall',
          title: '雨天与旧书摊之间',
          description: '不赶进度的那种重读。雨声、旧书页，还有几本舍不得读完的小书。',
          tags: const <String>['雨天', '旧书摊', '慢阅读'],
          itemTitles: const <String>[
            '猫与旧书店',
            '雨夜慢车',
            '纸上花园',
            '云上邮差',
            '夏日汽水',
          ],
          type: ShareListType.allAges,
          updatedLabel: '今天 21:14',
        ),
      ),
      MyListEntry(
        savedLabel: '昨天 23:02 保存',
        list: _list(
          id: 'local-draft-after-work-walk',
          title: '下班后的三分钟散步',
          description: '不用走很远。巷口、阳台和傍晚的风，刚好够把一天慢慢放下来。',
          tags: const <String>['下班后', '日常', '散步'],
          itemTitles: const <String>[
            '午后的面包店',
            '巷口的白猫',
            '天台上的风',
            '窗台上的盆栽',
            '旧唱片店',
          ],
          type: ShareListType.allAges,
          updatedLabel: '昨天 23:02',
        ),
      ),
      MyListEntry(
        savedLabel: '周一 22:40 保存',
        list: _list(
          id: 'local-draft-late-night',
          title: '只适合在深夜看的几本',
          description: '白天的书单太亮了。这几本适合关灯以后，留一盏小灯慢慢看。',
          tags: const <String>['深夜', '情绪浓度高', '慎入'],
          itemTitles: const <String>[
            '雨夜慢车',
            '星星落下的夜晚',
            '旧唱片店',
            '月亮背面',
            '晚班车第七节车厢',
            '落日之后才开门的书店',
          ],
          type: ShareListType.mixed,
          updatedLabel: '周一 22:40',
        ),
      ),
    ],
  );

  /// 已发布样目（2 份，均为全年龄）。
  static final List<MyListEntry> published = List<MyListEntry>.unmodifiable(
    <MyListEntry>[
      MyListEntry(
        savedLabel: '2 天前更新',
        list: _list(
          id: 'mine-published-rainy-rereads',
          title: '雨天适合重读的六本旧书',
          description: '不赶进度的那种重读。泡一壶茶，把熟悉的故事再翻一遍，书页里会多出一点上次没看见的东西。',
          tags: const <String>['慢阅读', '旧书摊', '雨天'],
          itemTitles: const <String>[
            '猫与旧书店',
            '雨夜慢车',
            '纸上花园',
            '云上邮差',
            '夏日汽水',
            '北境旅人',
          ],
          type: ShareListType.allAges,
          updatedLabel: '2 天前更新',
        ),
      ),
      MyListEntry(
        savedLabel: '上周更新',
        list: _list(
          id: 'mine-published-city-corners',
          title: '住在城市缝隙里的小东西',
          description: '不必走很远。下楼拐个弯，晒到太阳的窗台、巷口的猫和傍晚的风，都值得被认真记下来。',
          tags: const <String>['城市', '观察', '日常'],
          itemTitles: const <String>[
            '巷口的白猫',
            '窗台上的盆栽',
            '天台上的风',
            '午后的面包店',
            '旧唱片店',
          ],
          type: ShareListType.allAges,
          updatedLabel: '上周更新',
        ),
      ),
    ],
  );
}

class MyListsPage extends StatefulWidget {
  const MyListsPage({
    super.key,
    this.initialTab = MyListTab.drafts,
    this.drafts,
    this.published,
  });

  final MyListTab initialTab;

  /// 注入的草稿样目；为 null 时用 [MyListsSampleData.drafts]（传空列表可看空态）。
  final List<MyListEntry>? drafts;

  /// 注入的已发布样目；为 null 时用 [MyListsSampleData.published]。
  final List<MyListEntry>? published;

  @override
  State<MyListsPage> createState() => _MyListsPageState();
}

class _MyListsPageState extends State<MyListsPage> {
  late MyListTab _tab;
  late List<MyListEntry> _drafts;
  late List<MyListEntry> _published;

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab;
    _drafts = List<MyListEntry>.of(
      widget.drafts ?? MyListsSampleData.drafts,
    );
    _published = List<MyListEntry>.of(
      widget.published ?? MyListsSampleData.published,
    );
  }

  @override
  void didUpdateWidget(covariant MyListsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.drafts != widget.drafts) {
      _drafts = List<MyListEntry>.of(
        widget.drafts ?? MyListsSampleData.drafts,
      );
    }
    if (oldWidget.published != widget.published) {
      _published = List<MyListEntry>.of(
        widget.published ?? MyListsSampleData.published,
      );
    }
    if (oldWidget.initialTab != widget.initialTab) {
      _tab = widget.initialTab;
    }
  }

  void _changeTab(MyListTab next) {
    if (next == _tab) return;
    setState(() => _tab = next);
  }

  /// 点草稿 / 已发布卡片：进入编辑器（档位传全年龄，与「全年龄可见」口径一致）。
  void _openEditor(MyListEntry entry) {
    Navigator.of(context).push<void>(
      SharePlazaEditorEntry.editRoute(
        list: entry.list,
        shelf: ShareShelf.allAges,
        isOwner: true,
      ),
    );
  }

  /// 新建清单：选择作品 → 收藏+ → 去向选择器 → 编辑器。
  ///
  /// 只有右档确认并走完编辑器后，[PickItemsPage] 才会带着本地草稿返回；这里把
  /// 新草稿插到最前 / 把合并后的草稿替换回去，并停在草稿栏。取消返回则什么
  /// 都不改。
  Future<void> _openCreate() async {
    final ShareList? draft = await Navigator.of(context).push<ShareList>(
      MaterialPageRoute<ShareList>(
        builder: (BuildContext context) => PickItemsPage(
          drafts: List<ShareList>.unmodifiable(<ShareList>[
            for (final MyListEntry entry in _drafts) entry.list,
          ]),
        ),
      ),
    );
    if (!mounted || draft == null) return;
    setState(() {
      _tab = MyListTab.drafts;
      final MyListEntry entry = MyListEntry(
        list: draft,
        savedLabel: '${draft.updatedLabel} 保存',
      );
      final int index = _drafts.indexWhere(
        (MyListEntry item) => item.list.id == draft.id,
      );
      if (index >= 0) {
        _drafts[index] = entry;
      } else {
        _drafts.insert(0, entry);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool isDrafts = _tab == MyListTab.drafts;
    final List<MyListEntry> entries = isDrafts ? _drafts : _published;

    return Scaffold(
      backgroundColor: cs.surface,
      body: SafeArea(
        bottom: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
            child: Column(
              children: <Widget>[
                _MyListsTopBar(
                  onBack: () => Navigator.of(context).maybePop(),
                ),
                const _Masthead(),
                _MyListsTabRow(
                  tab: _tab,
                  count: entries.length,
                  onChanged: _changeTab,
                ),
                Expanded(
                  child: entries.isEmpty
                      ? _MyListsEmpty(
                          tab: _tab,
                          onCreate: _openCreate,
                        )
                      : ListView.separated(
                          key: ValueKey<String>('my-lists-list-${_tab.name}'),
                          padding: const EdgeInsets.fromLTRB(16, 2, 16, 24),
                          itemCount: entries.length,
                          separatorBuilder: (BuildContext context, int _) =>
                              const SizedBox(height: PlazaSpace.md),
                          itemBuilder: (BuildContext context, int index) {
                            final MyListEntry entry = entries[index];
                            return _MyListCard(
                              entry: entry,
                              index: index,
                              isDraft: isDrafts,
                              onOpen: () => _openEditor(entry),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
      bottomNavigationBar:
          entries.isEmpty ? null : _MyListsCreateBar(onCreate: _openCreate),
    );
  }
}

// ───────────────────────────── 顶栏 / 卷首 / 页签 ─────────────────────────────

class _MyListsTopBar extends StatelessWidget {
  const _MyListsTopBar({required this.onBack});

  final VoidCallback onBack;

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
                '我的清单',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PlazaType.pageTitle(context),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 卷首：栏目眉题 + 一句「私人书单」的按语 + 「草稿仅存本机」说明 + 藏书票章。
class _Masthead extends StatelessWidget {
  const _Masthead();

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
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
                    Text('私人书单', style: PlazaType.eyebrow(context)),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '收进来的，慢慢理成清单。',
                  style: PlazaType.pageTitle(context).copyWith(fontSize: 18),
                ),
                const SizedBox(height: 4),
                Text(
                  '草稿仅存本机，确认发布前不会上传。',
                  style: PlazaType.bodySmall(context).copyWith(
                    fontSize: 12.5,
                    height: 1.5,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          // 藏书票章：纯装饰，不抢标题；用淡紫容器 + Material outlined 图标。
          ExcludeSemantics(
            child: Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: cs.secondaryContainer,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: cs.outlineVariant.withValues(alpha: 0.55),
                ),
              ),
              child: Icon(
                Icons.collections_bookmark_outlined,
                size: 23,
                color: cs.onSecondaryContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MyListsTabRow extends StatelessWidget {
  const _MyListsTabRow({
    required this.tab,
    required this.count,
    required this.onChanged,
  });

  final MyListTab tab;
  final int count;
  final ValueChanged<MyListTab> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Row(
        children: <Widget>[
          SizedBox(
            width: 200,
            child: PlazaSegmentedTabs<MyListTab>(
              segments: const <PlazaSegment<MyListTab>>[
                PlazaSegment<MyListTab>(
                  value: MyListTab.drafts,
                  label: '草稿',
                  key: ValueKey<String>('my-lists-tab-drafts'),
                ),
                PlazaSegment<MyListTab>(
                  value: MyListTab.published,
                  label: '已发布',
                  key: ValueKey<String>('my-lists-tab-published'),
                ),
              ],
              selected: tab,
              onChanged: onChanged,
              semanticGroupLabel: '清单状态',
            ),
          ),
          const Spacer(),
          Text(
            '共 $count 份',
            maxLines: 1,
            style: PlazaType.meta(context).copyWith(fontSize: 12),
          ),
        ],
      ),
    );
  }
}

// ───────────────────────────── 清单索引卡 ─────────────────────────────

class _MyListCard extends StatelessWidget {
  const _MyListCard({
    required this.entry,
    required this.index,
    required this.isDraft,
    required this.onOpen,
  });

  final MyListEntry entry;
  final int index;
  final bool isDraft;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final ShareList list = entry.list;
    final String countLabel =
        '${list.totalCount} 条 · 全年龄可见 ${list.safeCount} 条';
    final String timeLabel =
        isDraft ? '${entry.savedLabel} · 仅本机' : entry.savedLabel;

    return Semantics(
      key: ValueKey<String>('my-list-card-${list.id}'),
      button: true,
      label: '${list.title}，${isDraft ? '草稿' : '已发布'}，$countLabel，$timeLabel',
      hint: isDraft ? '继续编辑清单' : '编辑清单',
      onTap: onOpen,
      excludeSemantics: true,
      child: Material(
        color: cs.surfaceContainer,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(PlazaRadius.card),
          side: BorderSide(color: cs.outlineVariant),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onOpen,
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final bool narrow = constraints.maxWidth < 330;
              final double deckWidth = narrow ? 58 : 70;
              final double gap = narrow ? 10 : 14;
              return Padding(
                padding: EdgeInsets.fromLTRB(
                  narrow ? 12 : 14,
                  13,
                  narrow ? 10 : 12,
                  13,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    CoverDeck(
                      items: list.visibleItems(ShareShelf.allAges),
                      width: deckWidth,
                      semanticLabel: '《${list.title}》的封面叠片',
                    ),
                    SizedBox(width: gap),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Row(
                            children: <Widget>[
                              _ListTypePill(type: list.type),
                              const Spacer(),
                              Text(
                                '编号 ${(index + 1).toString().padLeft(2, '0')}',
                                maxLines: 1,
                                style: PlazaType.meta(
                                  context,
                                  color: cs.onSurfaceVariant
                                      .withValues(alpha: 0.78),
                                  fontWeight: FontWeight.w600,
                                ).copyWith(
                                  fontSize: 10.5,
                                  letterSpacing: 0.3,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Text(
                            list.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: PlazaType.cardTitle(context).copyWith(
                              fontSize: narrow ? 16 : 17,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            countLabel,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: PlazaType.meta(
                              context,
                              color: cs.onSurface,
                              fontWeight: FontWeight.w500,
                            ).copyWith(fontSize: 11.5, height: 1.4),
                          ),
                          const SizedBox(height: 4),
                          Row(
                            children: <Widget>[
                              Icon(
                                isDraft
                                    ? Icons.schedule_rounded
                                    : Icons.public_rounded,
                                size: 13,
                                color: cs.onSurfaceVariant,
                              ),
                              const SizedBox(width: 4),
                              Expanded(
                                child: Text(
                                  timeLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: PlazaType.meta(context)
                                      .copyWith(fontSize: 11.5),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Divider(
                            height: 1,
                            thickness: 0.7,
                            color: cs.outlineVariant.withValues(alpha: 0.7),
                          ),
                          const SizedBox(height: 6),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Text(
                                isDraft ? '继续编辑' : '编辑清单',
                                style: PlazaType.action(
                                  context,
                                  color: cs.primary,
                                ).copyWith(fontSize: 12.5),
                              ),
                              const SizedBox(width: 2),
                              Icon(
                                Icons.arrow_forward_rounded,
                                size: 15,
                                color: cs.primary,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// 清单类型小标：全年龄 / 部分可见 / R18（不出现工程编号）。
class _ListTypePill extends StatelessWidget {
  const _ListTypePill({required this.type});

  final ShareListType type;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final (Color background, Color foreground, IconData icon) = switch (type) {
      ShareListType.allAges => (
          cs.secondaryContainer,
          cs.onSecondaryContainer,
          Icons.shield_outlined,
        ),
      ShareListType.mixed => (
          cs.tertiaryContainer,
          cs.onTertiaryContainer,
          Icons.filter_alt_outlined,
        ),
      ShareListType.matureOnly => (
          cs.errorContainer,
          cs.onErrorContainer,
          Icons.lock_outline_rounded,
        ),
      ShareListType.hidden => (
          cs.errorContainer,
          cs.onErrorContainer,
          Icons.visibility_off_outlined,
        ),
    };
    return Container(
      height: 24,
      padding: const EdgeInsets.only(left: 7, right: 8),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(PlazaRadius.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(icon, size: 12, color: foreground),
          const SizedBox(width: 4),
          Text(
            type.label,
            maxLines: 1,
            style: PlazaType.badge(context, color: foreground).copyWith(
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

// ───────────────────────────── 空态 / 底部主按钮 ─────────────────────────────

class _MyListsEmpty extends StatelessWidget {
  const _MyListsEmpty({required this.tab, required this.onCreate});

  final MyListTab tab;
  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool isDrafts = tab == MyListTab.drafts;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double minHeight =
            (constraints.maxHeight - 32).clamp(0.0, double.infinity);
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: minHeight),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                const PaperStatusIllustration(kind: PaperArtKind.empty),
                const SizedBox(height: PlazaSpace.xl),
                Text(
                  isDrafts ? '还没有本地草稿' : '还没有发布到广场的清单',
                  textAlign: TextAlign.center,
                  style: PlazaType.screenTitle(context).copyWith(fontSize: 19),
                ),
                const SizedBox(height: PlazaSpace.sm),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 280),
                  child: Text(
                    isDrafts
                        ? '从收藏里挑几本喜欢的作品，先起一份只存本机的清单草稿。'
                        : '整理好的清单会先留在本地，确认发布后才会出现在广场。',
                    textAlign: TextAlign.center,
                    style: PlazaType.body(
                      context,
                      color: cs.onSurfaceVariant,
                    ).copyWith(fontSize: 13.5),
                  ),
                ),
                const SizedBox(height: PlazaSpace.xl),
                FilledButton.icon(
                  key: const ValueKey<String>('my-lists-empty-create'),
                  onPressed: onCreate,
                  icon: const Icon(Icons.add_rounded, size: 20),
                  label: const Text('新建清单'),
                ),
                const SizedBox(height: PlazaSpace.sm),
                Text(
                  '草稿仅存本机，不占用发布额度',
                  textAlign: TextAlign.center,
                  style: PlazaType.meta(context),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _MyListsCreateBar extends StatelessWidget {
  const _MyListsCreateBar({required this.onCreate});

  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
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
                child: SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: FilledButton.icon(
                    key: const ValueKey<String>('my-lists-create'),
                    onPressed: onCreate,
                    icon: const Icon(Icons.add_rounded, size: 20),
                    label: const Text('新建清单'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
