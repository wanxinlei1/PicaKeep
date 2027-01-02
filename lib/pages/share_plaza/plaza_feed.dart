import 'package:flutter/material.dart';
import 'plaza_api.dart';
import 'plaza_discovery.dart';
import 'plaza_shared.dart';
import 'plaza_store.dart';
import 'widgets/plaza_discovery_bar.dart';

/// 每档各持有一份。离开档位后释放组件，不在后台构建另一档封面。
class PlazaShelfState {
  List<PlazaJson> lists = [];
  String section = 'hot', sort = 'latest';
  String? cursor, tag, event, artist;
  double offset = 0;
  int loadedAt = 0;
  int revision = -1;
}

/// 查询条件、分页与滚动位置按档位隔离。用户主动换档时只构建当前档。
class PlazaFeed extends StatefulWidget {
  const PlazaFeed(
      {super.key,
      required this.tier,
      required this.onOpen,
      this.shelf,
      this.kind,
      this.authorId,
      this.query = ''});
  final PlazaShelfState? shelf;
  final String tier, query;
  final String? kind, authorId;
  final ValueChanged<String> onOpen;

  @override
  State<PlazaFeed> createState() => _PlazaFeedState();
}

class _PlazaFeedState extends State<PlazaFeed> with WidgetsBindingObserver {
  final api = PlazaApi.instance;
  List<PlazaJson> lists = [];
  String section = 'hot', sort = 'latest';
  String? cursor, tag, event, artist, error;
  int request = 0;
  int _seenRevision = 0;
  Object? _seenAccount;
  bool loading = false;
  late final ScrollController scroll;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _seenRevision = api.revision;
    _seenAccount = api.user?['id'];
    api.addListener(reload);
    final shelf = widget.shelf;
    scroll = ScrollController(
        initialScrollOffset: shelf?.offset ?? 0, keepScrollOffset: false);
    if (shelf != null) {
      section = shelf.section;
      sort = shelf.sort;
      event = shelf.event;
      tag = shelf.tag;
      artist = shelf.artist;
      if (shelf.revision == api.revision && shelf.lists.isNotEmpty) {
        lists = shelf.lists;
        cursor = shelf.cursor;
        if (DateTime.now().millisecondsSinceEpoch - shelf.loadedAt < 300000) {
          return;
        }
      }
    }
    load();
  }

  @override
  void deactivate() {
    final shelf = widget.shelf;
    if (shelf != null) {
      if (scroll.hasClients) shelf.offset = scroll.offset;
      shelf.section = section;
      shelf.sort = sort;
      shelf.event = event;
      shelf.artist = artist;
      shelf.tag = tag;
      shelf.cursor = cursor;
      shelf.lists = lists;
    }
    super.deactivate();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    api.removeListener(reload);
    scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        ModalRoute.of(context)?.isCurrent == true &&
        TickerMode.valuesOf(context).enabled &&
        !loading &&
        lists.length <= 20) {
      load();
    }
  }

  void reload() {
    if (!mounted || (widget.tier == "r18" && !plazaAdultEnabled)) return;
    final account = api.user?['id'];
    final revisionChanged = api.revision != _seenRevision;
    final accountChanged = widget.kind != null && account != _seenAccount;
    if (!revisionChanged && !accountChanged) return;
    _seenRevision = api.revision;
    _seenAccount = account;
    lists = [];
    cursor = null;
    load(refresh: true);
  }

  void reset() {
    if (scroll.hasClients) scroll.jumpTo(0);
    lists = [];
    cursor = null;
    load();
  }

  Future<void> load({bool more = false, bool refresh = false}) async {
    final token = ++request;
    setState(() {
      loading = true;
      error = null;
    });
    final query = <String, String>{
      'tier': widget.tier,
      'section': section,
      'sort': sort,
      if (widget.query.isNotEmpty) 'q': widget.query,
      if (widget.kind != null) 'kind': widget.kind!,
      if (widget.authorId != null) 'authorId': widget.authorId!,
      if (more && cursor != null) 'cursor': cursor!,
      if (section == 'category' && tag != null) 'tag': tag!,
      if (section == 'comiket' && event != null) 'comiket': event!,
      if (section == 'artist' && artist != null) 'artist': artist!,
    };
    final before = more ? lists : <PlazaJson>[];
    void show(PlazaJson response) {
      if (!mounted || token != request) return;
      widget.shelf?.revision = api.revision;
      widget.shelf?.loadedAt = DateTime.now().millisecondsSinceEpoch;
      final rows = plazaRows(response['lists']);
      setState(() {
        lists = {
          for (final d in [...before, ...rows]) d['id']: d
        }.values.toList();
        cursor = response['nextCursor'];
      });
    }

    try {
      show(widget.kind == null
          ? await api.public('/lists', query, cached: show, refresh: refresh)
          : await api.request('/me/lists', query: query));
    } catch (e) {
      if (mounted && token == request) setState(() => error = plazaFailure(e));
    } finally {
      if (mounted && token == request) setState(() => loading = false);
    }
  }

  Future<void> _openCategorySheet() async {
    final grouped = <PlazaTagGroup, List<String>>{};
    for (final entry in plazaCategoryGroups()) {
      grouped.putIfAbsent(entry.group, () => <String>[]).add(entry.name);
    }
    final known = {for (final list in grouped.values) ...list};
    final extras = <String>{
      for (final d in lists) ...plazaStrings(d['themeTags'])
    }..removeAll(known);
    final value = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(18, 0, 18, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Wrap(spacing: 6, runSpacing: 6, children: [
                ActionChip(
                  label: const Text('全部主题'),
                  onPressed: () => Navigator.pop(c, ''),
                ),
              ]),
              for (final group in grouped.entries) ...[
                const SizedBox(height: 12),
                Text(
                  group.key.label,
                  style: Theme.of(c).textTheme.labelMedium,
                ),
                const SizedBox(height: 6),
                Wrap(spacing: 6, runSpacing: 6, children: [
                  for (final s in group.value)
                    ChoiceChip(
                      label: Text(s),
                      selected: tag == s,
                      onSelected: (_) => Navigator.pop(c, s),
                    ),
                ]),
              ],
              if (extras.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text('更多标签', style: Theme.of(c).textTheme.labelMedium),
                const SizedBox(height: 6),
                Wrap(spacing: 6, runSpacing: 6, children: [
                  for (final s in extras)
                    ChoiceChip(
                      label: Text(s),
                      selected: tag == s,
                      onSelected: (_) => Navigator.pop(c, s),
                    ),
                ]),
              ],
            ],
          ),
        ),
      ),
    );
    if (value == null || !mounted) return;
    tag = value.isEmpty ? null : value;
    reset();
  }

  Future<void> _requestComiketInput() async {
    final value = await plazaInput(
      context,
      '场次 1–300（支持 C110 或 110，留空清除）',
      initial: event == null ? '' : 'C$event',
    );
    if (value == null || !mounted) return;
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      event = null;
      reset();
      return;
    }
    final digits = trimmed.replaceFirst(RegExp(r'^[cC]'), '').trim();
    final n = int.tryParse(digits);
    if (n == null || n < 1 || n > 300) {
      plazaMessage(context, '请输入 1 至 300 的场次编号');
      return;
    }
    event = '$n';
    reset();
  }

  Future<void> _requestArtistInput() async {
    final value = await plazaInput(
      context,
      '画师名（留空清除）',
      initial: artist ?? '',
    );
    if (value == null || !mounted) return;
    final trimmed = value.trim();
    artist = trimmed.isEmpty ? null : trimmed;
    reset();
  }

  Widget discovery(BuildContext context) {
    return PlazaDiscoveryBar(
      section: section,
      sort: sort,
      event: event,
      artist: artist,
      tag: tag,
      onSectionSelected: (next) {
        if (next == section) {
          if (next == 'category') _openCategorySheet();
          return;
        }
        section = next;
        if (next == 'public' || next == 'comiket') sort = 'latest';
        reset();
      },
      onSortSelected: (next) {
        if (sort == next && artist == null) return;
        sort = next;
        reset();
      },
      onComiketSelected: (next) {
        event = next;
        reset();
      },
      onRequestComiketInput: _requestComiketInput,
      onRequestArtistInput: _requestArtistInput,
      onClearArtist: () => artist = null,
      onOpenCategorySheet: _openCategorySheet,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return RefreshIndicator(
        onRefresh: () => load(refresh: true),
        child: CustomScrollView(
            key: PageStorageKey(
                (widget.tier, widget.query, widget.kind, widget.authorId)),
            controller: scroll,
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              if (widget.kind == null && widget.authorId == null)
                SliverFloatingHeader(
                    animationStyle: MediaQuery.disableAnimationsOf(context)
                        ? AnimationStyle.noAnimation
                        : const AnimationStyle(
                            duration: Duration(milliseconds: 180),
                            reverseDuration: Duration(milliseconds: 180),
                            curve: Curves.easeOutCubic,
                            reverseCurve: Curves.easeOutCubic),
                    child: discovery(context)),
              SliverPadding(
                  padding: const EdgeInsets.fromLTRB(14, 8, 14, 106),
                  sliver: SliverList.builder(
                      itemCount: lists.length + 2,
                      itemBuilder: (context, i) {
                        if (i == 0) {
                          return Column(children: [
                            if (error != null)
                              ListTile(
                                  leading: const Icon(Icons.cloud_off_outlined),
                                  title: Text(error!),
                                  subtitle: lists.isEmpty
                                      ? null
                                      : const Text('正在显示本地缓存，内容可能已过期'),
                                  trailing: TextButton(
                                      onPressed: () => load(refresh: true),
                                      child: const Text('重试'))),
                          ]);
                        }
                        if (i == lists.length + 1) {
                          return Center(
                              child: Padding(
                                  padding: const EdgeInsets.all(20),
                                  child: loading
                                      ? const CircularProgressIndicator()
                                      : cursor != null
                                          ? TextButton(
                                              onPressed: () => load(more: true),
                                              child: const Text('加载更多'))
                                          : Text(lists.isEmpty && error == null
                                              ? '暂无符合条件的清单'
                                              : '')));
                        }
                        final d = lists[i - 1];
                        final author = d['author'] as PlazaJson;
                        return Card(
                            elevation: 0,
                            clipBehavior: Clip.antiAlias,
                            color: colors.surfaceContainerLow,
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(18)),
                            margin: const EdgeInsets.only(bottom: 12),
                            child: InkWell(
                                onTap: () => widget.onOpen(d['id']),
                                child: Padding(
                                    padding: const EdgeInsets.all(14),
                                    child: Row(children: [
                                      PlazaCover(d['coverRef'], width: 76),
                                      const SizedBox(width: 14),
                                      Expanded(
                                          child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                            Text(
                                                [
                                                  if (d['status'] == 'hidden')
                                                    '不显示',
                                                  if (d['pinned'] == true) '置顶',
                                                  if (d['recommended'] == true)
                                                    '推荐',
                                                  author['displayName'] ??
                                                      author['login']
                                                ].join(' · '),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                    color: colors.primary,
                                                    fontSize: 12)),
                                            const SizedBox(height: 4),
                                            Text(d['title'],
                                                style: Theme.of(context)
                                                    .textTheme
                                                    .titleMedium,
                                                maxLines: 2,
                                                overflow:
                                                    TextOverflow.ellipsis),
                                            if ((d['description'] ?? '')
                                                .isNotEmpty)
                                              Text(d['description'],
                                                  maxLines: 2,
                                                  overflow:
                                                      TextOverflow.ellipsis),
                                            const SizedBox(height: 8),
                                            Text(
                                                [
                                                  '${d['totalCount']} 部',
                                                  '♡ ${d['likes']}',
                                                  ...plazaStrings(
                                                          d['themeTags'])
                                                      .take(3)
                                                ].join('  ·  '),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: Theme.of(context)
                                                    .textTheme
                                                    .bodySmall),
                                          ])),
                                    ]))));
                      })),
            ]));
  }
}
