/// 广场搜索页（当前只按清单 ID 搜索）。
///
/// 从顶栏搜索按钮进入；只搜索当前档位下可见（`isVisibleOn`）且未被下架 /
/// 作者未被封禁的清单，避免全年龄档通过 ID 搜到 R18-only 清单。搜索按 ID
/// 的大小写不敏感子串匹配；点结果继续走广场页的 `_openDetail`（保留收藏/最近
/// 状态）。顶栏固定的「搜索清单」页，后续若扩展为标题/标签搜索在此加即可。
library;

import 'package:flutter/material.dart';

import '../mock_data.dart';
import '../moderation_store.dart';
import '../models.dart';
import '../tokens.dart';
import '../widgets/share_list_card.dart';

class PlazaSearchPage extends StatefulWidget {
  const PlazaSearchPage({
    super.key,
    required this.shelf,
    required this.onOpenList,
  });

  final ShareShelf shelf;
  final ValueChanged<ShareList> onOpenList;

  @override
  State<PlazaSearchPage> createState() => _PlazaSearchPageState();
}

class _PlazaSearchPageState extends State<PlazaSearchPage> {
  final TextEditingController _controller = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String get _normalizedQuery => _query.trim().toLowerCase();

  List<ShareList> _results() {
    final String q = _normalizedQuery;
    if (q.isEmpty) return const <ShareList>[];
    return <ShareList>[
      for (final ShareList list in SharePlazaMock.lists)
        if (list.isVisibleOn(widget.shelf) &&
            ModerationStore.instance.isListPubliclyVisible(list) &&
            list.id.toLowerCase().contains(q))
          list,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey<String>('plaza-search-page'),
      backgroundColor: cs.surface,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: plazaContentMaxWidth),
            child: Column(
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 10, 0),
                  child: SizedBox(
                    height: 48,
                    child: Row(
                      children: <Widget>[
                        IconButton(
                          key: const ValueKey<String>('plaza-search-back'),
                          tooltip: '返回广场',
                          onPressed: () => Navigator.of(context).maybePop(),
                          icon: Icon(
                            Icons.arrow_back_rounded,
                            color: cs.onSurface,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            '搜索清单',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: PlazaType.pageTitle(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                  child: TextField(
                    key: const ValueKey<String>('plaza-search-field'),
                    controller: _controller,
                    autofocus: true,
                    onChanged: (String value) => setState(() => _query = value),
                    textInputAction: TextInputAction.search,
                    style: PlazaType.body(context).copyWith(fontSize: 15),
                    decoration: InputDecoration(
                      hintText: '输入清单 ID，例如 rainy-rereads',
                      prefixIcon: Icon(
                        Icons.search_rounded,
                        color: cs.onSurfaceVariant,
                      ),
                      suffixIcon: _query.isEmpty
                          ? null
                          : IconButton(
                              key: const ValueKey<String>(
                                'plaza-search-clear',
                              ),
                              tooltip: '清空搜索',
                              onPressed: () {
                                _controller.clear();
                                setState(() => _query = '');
                              },
                              icon: Icon(
                                Icons.close_rounded,
                                size: 20,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                      filled: true,
                      fillColor: cs.surfaceContainerLow,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: BorderSide(color: cs.outlineVariant),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: BorderSide(color: cs.outlineVariant),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: BorderSide(color: cs.primary, width: 1.3),
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 4, 16, 4),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '目前只支持按清单 ID 搜索；只搜当前档位下可浏览的清单。',
                      style: PlazaType.meta(context).copyWith(
                        fontSize: 11.5,
                        height: 1.45,
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: AnimatedBuilder(
                    animation: ModerationStore.instance,
                    builder: (BuildContext context, Widget? child) {
                      final List<ShareList> results = _results();
                      if (_normalizedQuery.isEmpty) {
                        return const _SearchHint(
                          key: ValueKey<String>('plaza-search-hint'),
                        );
                      }
                      if (results.isEmpty) {
                        return _SearchEmpty(
                          key: const ValueKey<String>('plaza-search-empty'),
                          query: _query.trim(),
                        );
                      }
                      return ListView(
                        key: const ValueKey<String>('plaza-search-results'),
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                        children: <Widget>[
                          Padding(
                            padding: const EdgeInsets.fromLTRB(2, 0, 2, 10),
                            child: Text(
                              '找到 ${results.length} 份清单',
                              key: const ValueKey<String>(
                                'plaza-search-count',
                              ),
                              style: PlazaType.meta(context).copyWith(
                                fontSize: 12,
                              ),
                            ),
                          ),
                          for (int i = 0; i < results.length; i++) ...<Widget>[
                            if (i > 0) const SizedBox(height: 12),
                            _SearchResult(
                              key: ValueKey<String>(
                                'plaza-search-result-${results[i].id}',
                              ),
                              list: results[i],
                              shelf: widget.shelf,
                              onOpen: () => widget.onOpenList(results[i]),
                            ),
                          ],
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SearchHint extends StatelessWidget {
  const _SearchHint({super.key});

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 34, 24, 28),
      children: <Widget>[
        Center(
          child: Container(
            width: double.infinity,
            constraints: const BoxConstraints(maxWidth: 420),
            padding: const EdgeInsets.fromLTRB(22, 28, 22, 24),
            decoration: BoxDecoration(
              color: cs.surfaceContainer,
              borderRadius: BorderRadius.circular(PlazaRadius.card),
              border: Border.all(color: cs.outlineVariant),
            ),
            child: Column(
              children: <Widget>[
                Icon(
                  Icons.manage_search_rounded,
                  size: 32,
                  color: cs.onSurfaceVariant,
                ),
                const SizedBox(height: 12),
                Text(
                  '按清单 ID 搜索',
                  style: PlazaType.sectionTitle(context).copyWith(
                    fontSize: 15,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '清单 ID 在清单详情里查看和复制；输入 ID 或其中的一段即可。\n例如 rainy-rereads、goodbye-letters。',
                  textAlign: TextAlign.center,
                  style: PlazaType.bodySmall(
                    context,
                    color: cs.onSurfaceVariant,
                  ).copyWith(fontSize: 13, height: 1.6),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _SearchEmpty extends StatelessWidget {
  const _SearchEmpty({super.key, required this.query});

  final String query;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 34, 24, 28),
      children: <Widget>[
        Center(
          child: Container(
            width: double.infinity,
            constraints: const BoxConstraints(maxWidth: 420),
            padding: const EdgeInsets.fromLTRB(22, 28, 22, 24),
            decoration: BoxDecoration(
              color: cs.surfaceContainer,
              borderRadius: BorderRadius.circular(PlazaRadius.card),
              border: Border.all(color: cs.outlineVariant),
            ),
            child: Column(
              children: <Widget>[
                Icon(
                  Icons.search_off_rounded,
                  size: 30,
                  color: cs.onSurfaceVariant,
                ),
                const SizedBox(height: 12),
                Text(
                  '没有找到匹配的清单 ID',
                  style: PlazaType.sectionTitle(context).copyWith(
                    fontSize: 15,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '没有 ID 包含「$query」的可见清单。\n只搜索当前档位下可浏览的清单。',
                  textAlign: TextAlign.center,
                  style: PlazaType.bodySmall(
                    context,
                    color: cs.onSurfaceVariant,
                  ).copyWith(fontSize: 13, height: 1.55),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _SearchResult extends StatelessWidget {
  const _SearchResult({
    super.key,
    required this.list,
    required this.shelf,
    required this.onOpen,
  });

  final ShareList list;
  final ShareShelf shelf;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(left: 2, bottom: 6),
          child: Row(
            children: <Widget>[
              Icon(
                Icons.tag_rounded,
                size: 14,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  '清单 ID · ${list.id}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PlazaType.meta(
                    context,
                    color: cs.onSurface,
                    fontWeight: FontWeight.w600,
                  ).copyWith(fontSize: 11.5),
                ),
              ),
            ],
          ),
        ),
        ShareListCard(
          list: list,
          shelf: shelf,
          onOpenDetail: onOpen,
        ),
      ],
    );
  }
}
